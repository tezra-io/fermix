#!/usr/bin/env perl
# Test-only fake compux sidecar for the fermix PortDriver adapter. Autoflush so a
# one-line reply reaches the Port immediately.
#
# It speaks protocol 13 on protocol 12's framing: every inbound line is a tagged `request` or
# `control` frame carrying a `request_id`, and every reply echoes that id inside a
# tagged `response` or `control_ack`. A reply that hands back coordinates mints an
# `observation_id`; a pointer action that names none, or names one this fake has
# retired, is refused with a `not_sent` receipt exactly as the helper does.
#
# Protocol 9 added the references: `elements` hands back controls carrying an
# `element_ref`, `press` and `set_value` address one, and a pointer action may
# address one INSTEAD of a point. Every refusal the helper has for them is here
# too — a fake that refused LESS than the helper would let a request shape the
# helper rejects pass every test in this repo.
#
# Protocol 11 adds the bound window: `select_target` binds one window from a
# `windows` listing and answers a `target_id`, what it bound, by which methods it
# can be reached, whether its accessibility window was bound, and a first
# observation of that window alone; `release_target` ends it; every action inside
# it carries `target_id`. Every refusal the helper has for a bound window is here
# too — a window that went away, one that is minimized, one something covers, one
# with no accessibility window, a missing on-screen indicator and the two capture
# failures — because a fake that refused LESS than the helper would leave every
# one of those paths unproven. `idle_ms` answers `front_is_target` beside its
# reading, which is what tells the person working in THIS window from the person
# working elsewhere.
#
# Protocol 12 (M86 P2) names controls the same way on every platform: a
# normalised `role` beside the platform's `native_role`, the `verbs` each control
# has a route for (replacing `actions` and `settable`), `secure` on a field whose
# value is never read, and the verbs on a reference (`focus`, `select`, `toggle`,
# `expand`, `collapse`, `scroll_to`) addressed exactly as `press` is.
#
# Protocol 13 binds a window in the mode `select_target` names, every time
# (compux PROTOCOL.md §10.2, modelled on compux's own `test/support/fake_sidecar.pl`):
# a selection with no `mode` is `invalid_argument`, a semantic one on a session that
# binds visual only is `semantic_binding_unavailable` (any mode on one that binds no
# window is `target_binding_unavailable`), and `mode` on any action but
# `select_target` and `windows` is `unknown_field`. A semantic binding answers `ax`
# alone with no observation, places no control it lists, and refuses what needs a
# picture of the window or the person's pointer and keys `visual_binding_required`
# (`type` by reference with an image check or a region included); its controls not
# answering, at the selection or on a request naming it, are `ax_binding_unavailable`;
# a semantic selection or listing that names a display is `invalid_argument`, and a
# semantic listing places no row and mints no observation. `windows` rows and the
# selection carry the `identity` the window's process proves (here none, `null`, as
# for ad-hoc signed code), and the selection, a reply that notes the bound window
# and the receipt of an action naming it carry the `target_mode` it was bound in.
#
# Protocol 10 replaced `screenshot_after` with `check`, and a mutating success
# answers exactly what its request asked for: `image` returns the view the action
# acted in (this fake settles instantly, so its timings are zero), `semantic`
# returns the control read again as `element_after`, `none` returns the receipt
# alone. Every mutating success carries `check` AND `timings_ms` — a fake that
# omitted either, or that could never time out, would be KINDER than the helper
# and every test built on it would prove nothing.
#
# The stdin loop NEVER blocks on a request it cannot answer yet, which is the
# whole point of the control channel: `defer` records the id and keeps reading, so
# a control arriving afterwards is answered WHILE that request is still open and
# its ack can name it. A fake that slept here would let a Fermix adapter which
# serialised controls behind actions pass every test.
#
# Actions:
#   hello       the identity handshake
#   hang        sleep, never reply           (the action deadline)
#   boom        exit 7                       (a sidecar that dies mid-request)
#   defer       record the id, answer only once a control releases it
#   late        record the id, answer it (with "late":true) only when the
#               NEXT request arrives, just before answering that one: a
#               request the helper finished after its caller stopped waiting
#   refuse      ok:false + error + a not_sent receipt (a refused mutation)
#   no_receipt  ok:true with NO receipt on a mutating action (the protocol fault)
#   cancel_check  ok:false + "cancelled" with a SENT receipt carrying no check:
#                 the input went out and the settle was cancelled under it
#   screenshot/windows -> a minted observation
#   elements    -> a minted observation plus the controls it named, one of each
#                  kind the summary has to render: pressable, settable, disabled
#   press       -> an `ax` receipt, effect not_observed (an AX return is a
#                  dispatch result, not an effect), plus the control read again
#   set_value   -> an `ax` receipt, effect verified (or not_observed for the
#                  secure field, which reads back masked)
#   anything else -> ok + pong, with a receipt when the action is mutating, and
#                  with the evidence its `check` asked for
#
# Env: FAKE_PROTO (reported protocol_version), FAKE_SIDECAR_GENERATION,
#      FAKE_CONTROL_MODE ("ack" default, "refuse" to answer ok:false),
#      FAKE_OBSERVATION_ERROR (an addressing/geometry code to refuse every
#      pointer action with, e.g. "expired_observation"),
#      FAKE_ELEMENT_ERROR (an element code to refuse every referenced action
#      with, e.g. "element_disabled"),
#      FAKE_FOREGROUND_CHANGED (1 to report that an AX action took the front),
#      FAKE_SETTLE ("stable" default, "timeout" for a view that never settled),
#      FAKE_CHANGED (1 default, 0 for a view identical to the one acted on),
#      FAKE_TARGET_ERROR (a bound-window code to refuse every action carrying a
#      `target_id` with, e.g. "target_minimized" — each of the bound-window
#      codes is a code of its own, never folded into a neighbour),
#      FAKE_NO_TARGETS (1 for a build that advertises no window binding),
#      FAKE_TARGET_MODES (the `target_modes` its hello lists, as JSON:
#      `["semantic","visual"]` default, `["visual"]` for X11 or a macOS without
#      the private window-id function; `[]` under FAKE_NO_TARGETS),
#      FAKE_INDICATOR ("present" default, "missing" for a bundle with none),
#      FAKE_AX_BINDING ("bound" default; "unavailable" drops `ax` from a visual
#      binding's methods and refuses a semantic selection `ax_binding_unavailable`,
#      which binds nothing),
#      FAKE_AX_WITHDRAWN (1 for a semantic binding whose accessibility window stops
#      answering: every request naming it is `ax_binding_unavailable`),
#      FAKE_FRONT_IS_TARGET (1 to report the bound window as the front one),
#      FAKE_TARGET_CHILDREN (1 to report a second window of the same process).
use strict;
use warnings;
$| = 1;

my $proto        = $ENV{FAKE_PROTO} // 13;
my $BOOT         = $ENV{FAKE_SIDECAR_GENERATION} // 'boot-fake';
my $CONTROL_MODE = $ENV{FAKE_CONTROL_MODE} // 'ack';
my $OBS_ERROR    = $ENV{FAKE_OBSERVATION_ERROR};
my $ELEMENT_ERROR = $ENV{FAKE_ELEMENT_ERROR};
my $FOREGROUND   = $ENV{FAKE_FOREGROUND_CHANGED} ? 'true' : 'false';
my $SETTLE       = $ENV{FAKE_SETTLE} // 'stable';
my $CHANGED      = (defined $ENV{FAKE_CHANGED} && $ENV{FAKE_CHANGED} eq '0') ? 'false' : 'true';
my $TARGET_ERROR = $ENV{FAKE_TARGET_ERROR};
my $INDICATOR    = $ENV{FAKE_INDICATOR} // 'present';
my $AX_BINDING   = $ENV{FAKE_AX_BINDING} // 'bound';
my $AX_WITHDRAWN = $ENV{FAKE_AX_WITHDRAWN} ? 1 : 0;
my $FRONT        = $ENV{FAKE_FRONT_IS_TARGET} ? 'true' : 'false';
my $TARGETS      = $ENV{FAKE_NO_TARGETS} ? 'false' : 'true';
my $TARGET_MODES = $ENV{FAKE_NO_TARGETS} ? '[]' : ($ENV{FAKE_TARGET_MODES} // '["semantic","visual"]');
my $CHILDREN     = $ENV{FAKE_TARGET_CHILDREN}
    ? qq(,"children":[{"window_id":9,"app":"Fixture","title":"Second window"}])
    : '';

# The targets this fake has bound, in the order they were asked for. Mirrors the
# helper: one target at a time, and selecting again REPLACES it.
my $TARGET_SEQ = 0;
my $BOUND = 0;
my $TARGET_MODE;

# What a semantic binding serves (PROTOCOL.md §10.2): `elements` without a region,
# `wait_for`, the verbs on a reference and `type` with one, under the checks `none`
# and `semantic`. Anything else that names it needs a picture.
my %SEMANTIC_SERVES = map { $_ => 1 } qw(
    elements wait_for press set_value focus select toggle expand collapse scroll_to
);

# One counter per process, so an id from a sidecar that died can never resolve in
# its successor: the boot generation is part of the id.
my $OBS_SEQ = 0;

# Mirrors the helper's addressed set: each of these is aimed INTO an observation,
# so each needs an `observation_id` and refuses a `region`.
my %ADDRESSED = map { $_ => 1 } qw(
    left_click right_click double_click mouse_move left_click_drag scroll inspect
    press set_value focus select toggle expand collapse scroll_to
);

# Mirrors the helper's element set: addressed by a control, never by a point.
my %ELEMENT_ONLY = map { $_ => 1 } qw(press set_value focus select toggle expand collapse scroll_to);

# The references this fake has minted, and what each control answers to. `e1`
# presses, `e2` is a settable field, `e3` is the secure field whose read-back is
# masked, `e4` is disabled and `e5` offers no accessibility action at all.
my %ELEMENTS = map { $_ => 1 } qw(e1 e2 e3 e4 e5);

# Mirrors the helper's producing set: each of these MINTS an observation.
my %PRODUCES = map { $_ => 1 } qw(screenshot elements windows wait_for_change);

# Mirrors the helper's viewing set: these may NAME an image beside their region,
# which says the rectangle is read in that image's pixels. `windows` is not one of
# them — it answers in the full display's own space and takes no id.
my %VIEWING = map { $_ => 1 } qw(screenshot elements wait_for_change);

# Both sides start at 1 and the gate owns every later value, which it publishes in
# each ack. Walking it — rather than answering a constant — is what proves a
# consumer reads the ack's number instead of assuming one.
my $AUTH = 1;
my $deferred;
my $late;

# Mirrors Compux.Protocol's read-only set, plus the operational verbs that are not
# model actions: only a mutating action carries a receipt.
my %READ_ONLY = map { $_ => 1 } qw(
    screenshot mouse_move wait inspect wait_for_change elements windows
    select_target release_target wait_for
    hello probe idle_ms wait_for_idle hang defer no_receipt
);

# Mirrors the helper's targetable set: everything that looks at, or acts inside,
# ONE window. `windows` enumerates the desktop's, `wait` and `wait_for_change`
# have no target to name, and the two target verbs are not inside one.
my %TARGETABLE = map { $_ => 1 } qw(
    screenshot elements inspect left_click right_click double_click mouse_move
    left_click_drag scroll type key paste press set_value
    focus select toggle expand collapse scroll_to wait_for
);

sub envelope {
    my ($id) = @_;
    return qq("request_id":"$id","sidecar_generation":"$BOOT","session_generation":1);
}

# This fake settles instantly and encodes nothing, so every phase but the input
# costs zero — reported, never omitted: a mutating success without `timings_ms` is
# a shape the helper never sends.
my $TIMINGS = qq("timings_ms":{"input":1,"settle":0,"capture":0,"encode":0});

# The evidence a mutating success carries, which is the evidence its request asked
# for. An image check also says whether the view settled and whether it differs
# from the one acted on; a semantic check answers neither, being a reading of one
# control rather than a picture.
sub check_field {
    my ($kind) = @_;
    return qq("check":{"kind":"image","settle":"$SETTLE","changed":$CHANGED}) if $kind eq 'image';
    return qq("check":{"kind":"$kind"});
}

sub requested_check {
    my ($line) = @_;
    my ($kind) = $line =~ /"check":"([^"]*)"/;
    return defined $kind ? $kind : 'none';
}

sub receipt {
    my ($dispatch, $kind, $mode) = @_;
    my $check = defined $kind ? ',' . check_field($kind) : '';
    $mode = '' unless defined $mode;
    return qq("receipt":{"dispatch":"$dispatch","effect":"unknown",)
        . qq("input_method":"foreground_hid",$TIMINGS$check$mode});
}

# Protocol 13: whether a request names the window bound now.
sub names_bound {
    my ($line) = @_;
    return $BOUND && $line =~ /"target_id":"t$TARGET_SEQ"/;
}

# The mode a receipt of an action naming the bound window says it was bound in.
sub mode_for {
    my ($line) = @_;
    return names_bound($line) ? qq(,"target_mode":"$TARGET_MODE") : '';
}

# A reply about the bound window notes it: its id, its mode and the windows of its
# own that appeared since (none here).
sub noted_for {
    my ($line) = @_;
    return '' unless names_bound($line);
    return qq("target_id":"t$TARGET_SEQ","target_mode":"$TARGET_MODE","children":[],);
}

# `type` is served only by reference, and then held to the same check and region
# rules as every verb it serves (compux `picture_need`).
sub needs_picture {
    my ($action, $line) = @_;
    my $served = $action eq 'type' ? $line =~ /"element_ref":"/ : $SEMANTIC_SERVES{$action};
    return 1 unless $served;
    return 1 if $line =~ /"region":\{/;
    return $line =~ /"check":(?:"image"|\{"kind":"image")/ ? 1 : 0;
}

# A refusal of a selection or a listing, which dispatches nothing and so carries
# no receipt.
sub bare_refusal {
    my ($id, $code, $detail) = @_;
    print qq({"type":"response",) . envelope($id)
        . qq(,"ok":false,"error":"$code","detail":"$detail"}\n);
}

# The refusal of a mode this session does not bind in: semantic on a session that
# binds visual only, by name; any mode on a session that binds no window at all, as
# every selection there always was.
sub unbound_mode {
    my ($id, $mode) = @_;
    if ($mode eq 'semantic' && $TARGET_MODES ne '[]') {
        bare_refusal($id, 'semantic_binding_unavailable', 'no window is bound semantic on this session');
        return;
    }
    bare_refusal($id, 'target_binding_unavailable', 'this session binds no window');
}

sub binds_in {
    my ($mode) = @_;
    return index($TARGET_MODES, qq("$mode")) >= 0;
}

# The receipt an accessibility action earns: the `ax` method, the effect its own
# read-back proved, whether the action pulled its application to the front, and
# the control read again.
sub ax_receipt {
    my ($effect, $mode) = @_;
    return qq("receipt":{"dispatch":"sent","effect":"$effect","input_method":"ax",)
        . qq("foreground_changed":$FOREGROUND,$TIMINGS,) . check_field('semantic') . $mode . qq(});
}

sub control {
    my ($id, $action) = @_;
    my $ok = ($CONTROL_MODE eq 'refuse') ? 'false' : 'true';
    $AUTH++;

    my $in_flight = defined $deferred ? qq("$deferred") : 'null';
    print qq({"type":"control_ack",) . envelope($id)
        . qq(,"action":"$action","ok":$ok,)
        . qq("authorization_generation":$AUTH,"in_flight_request_id":$in_flight}\n);

    # The barrier is installed, so the held request answers as a cancelled one:
    # some of its input reached the screen, which is what `partial` says.
    if (defined $deferred && $ok eq 'true') {
        print qq({"type":"response",) . envelope($deferred)
            . qq(,"ok":false,"error":"cancelled",) . receipt("partial") . qq(}\n);
        undef $deferred;
    }
}

# The addressing half of the wire (protocol 11), matching the helper on BOTH
# sides: an action aimed into an observation must name it and must not
# carry a rectangle; an action that aims at nothing must not name one at all; and
# a target named twice, or named by a reference nobody minted, is refused before
# anything is dispatched. A fake that refused LESS than the helper would let a
# request shape the helper rejects pass every test here. Any refusal below
# dispatched nothing. Returns 1 when the request was answered with a refusal.
sub refuse_addressing {
    my ($id, $action, $line) = @_;
    my $names_image = $line =~ /"observation_id":"[^"]/;
    my ($reference) = $line =~ /"element_ref":"([^"]*)"/;
    my $has_point = $line =~ /"(?:x|from|to)":/;
    my ($target) = $line =~ /"target_id":"([^"]*)"/;

    my $code;
    my $detail = 'the fake sidecar refused it';
    # The turn a Fermix request names (`ComputerDriver.with_turn/2`) is no
    # action's field, so the helper refuses one that reaches it.
    if ($line =~ /"fermix_turn":/) { $code = 'unknown_field'; }
    # v13: `mode` names how a window is bound or listed, and nothing else takes it.
    elsif ($line =~ /"mode":/ && $action ne 'select_target' && $action ne 'windows') {
        $code = 'unknown_field';
    }
    # v11: a target on an action that does not act inside one window is a field
    # the helper does not accept there, and an action INSIDE a bound window
    # carries every refusal the binding can produce.
    elsif (defined $target && !$TARGETABLE{$action}) { $code = 'unknown_field'; }
    elsif (defined $target && $TARGET_ERROR)      { $code = $TARGET_ERROR; }
    elsif (names_bound($line) && $TARGET_MODE eq 'semantic' && needs_picture($action, $line)) {
        $code = 'visual_binding_required';
        $detail = "$action needs a picture of the window or the person's pointer and keys, "
            . 'and Fixture — Fixture window is bound semantic: work by control (`elements` and '
            . 'the verbs on a reference), or select it again with mode visual';
    }
    elsif (names_bound($line) && $TARGET_MODE eq 'semantic' && $AX_WITHDRAWN) {
        $code = 'ax_binding_unavailable';
        $detail = 'the accessibility window that Fixture — Fixture window was bound through '
            . 'refused to answer, so its controls cannot be reached: the Accessibility grant '
            . 'may have been withdrawn, or the application is not responding';
    }
    if (!defined $code) {
        if ($ADDRESSED{$action}) {
            if    ($line =~ /"region":/)                 { $code = 'unknown_field'; }
            elsif (!$names_image)                        { $code = 'observation_required'; }
            elsif (defined $reference && $has_point)     { $code = 'addressing_conflict'; }
            elsif ($ELEMENT_ONLY{$action} && !defined $reference) { $code = 'element_required'; }
            elsif (defined $reference && !$ELEMENTS{$reference})  { $code = 'stale_element'; }
            elsif (defined $reference && $ELEMENT_ERROR) { $code = $ELEMENT_ERROR; }
            elsif ($OBS_ERROR)                           { $code = $OBS_ERROR; }
        }
        elsif (defined $reference) {
            # `type`, `key`, `wait`, `windows` and the viewing actions address no
            # control, so a reference on one is a field the helper does not accept.
            $code = 'unknown_field';
        }
        elsif ($names_image && !$VIEWING{$action}) {
            # `type`, `key`, `wait`, `windows`, the operational verbs: they read no
            # coordinates, so an observation_id on one is a field the helper does not
            # accept there.
            $code = 'unknown_field';
        }
    }
    return 0 unless $code;

    # A receipt rides only an action that is not read-only, refusals included
    # (compux `main.rs` `receipt/4`): a refused look has none.
    my $receipt = $READ_ONLY{$action} ? '' : ',' . receipt("not_sent", undef, mode_for($line));
    print qq({"type":"response",) . envelope($id)
        . qq(,"ok":false,"error":"$code","detail":"$detail"$receipt}\n);
    return 1;
}

sub observation {
    my ($kind) = @_;
    $OBS_SEQ++;
    return qq("observation_id":"$BOOT-$OBS_SEQ","observation_kind":"$kind",)
        . qq("captured_at_monotonic_ns":1000);
}

# The picture a mutating action's `check: "image"` answers with: an image like any
# other, minting its own id, which is the one the caller's next action names.
sub check_image {
    return observation('image')
        . qq(,"data":"cG5n","mime":"image/jpeg","width":100,"height":80,)
        . qq("region":{"x":0,"y":0,"w":100,"h":80});
}

# The control a `check: "semantic"` answers with, read again after the action.
# `present` is ALWAYS there and is the first thing the consumer reads: a control
# that no longer answers is `{"present": false}` and nothing else, which is the
# most informative thing the re-read has to say. A control whose value is withheld
# carries none at all rather than a masked one.
sub element_after {
    my ($role, $label, $enabled, $value) = @_;
    return qq("element_after":{"present":false}) unless defined $role;
    my $named = defined $label ? qq(,"label":"$label") : '';
    my $held  = defined $value ? qq(,"value":"$value") : '';
    return qq("element_after":{"present":true,"role":"$role"$named,"enabled":$enabled$held});
}

# One control of each kind the summary has to render, exactly as the helper lists
# them: a pressable button, a settable field, a secure field, a disabled button,
# and one that offers no accessibility action at all.
sub elements_body {
    return qq("elements":[)
        . qq({"element_ref":"e1","role":"button","native_role":"AXButton","label":"Save",)
        . qq("enabled":true,"verbs":["press","focus"],)
        . qq("bounds":{"x":10,"y":20,"w":60,"h":24},"path":["Document","Toolbar"],)
        . qq("x":40,"y":32},)
        . qq({"element_ref":"e2","role":"textfield","native_role":"AXTextField",)
        . qq("label":"Search","value":"chess","enabled":true,"verbs":["set_value","type"],)
        . qq("bounds":{"x":10,"y":60,"w":200,"h":24},"path":["Toolbar"],"x":110,"y":72},)
        . qq({"element_ref":"e3","role":"textfield","native_role":"AXSecureTextField",)
        . qq("label":"Password","secure":true,"enabled":true,"verbs":["set_value"],)
        # A secure field's contents are never read, so it carries no `value` at all.
        . qq("bounds":{"x":10,"y":90,"w":200,"h":24},"path":["Toolbar"],"x":110,"y":102},)
        . qq({"element_ref":"e4","role":"button","native_role":"AXButton","label":"Delete",)
        . qq("enabled":false,"verbs":["press"],)
        . qq("bounds":{"x":10,"y":120,"w":60,"h":24},"path":["Document"],"x":40,"y":132},)
        . qq({"element_ref":"e5","role":"image","native_role":"AXImage","label":"Board",)
        . qq("enabled":true,"verbs":[],)
        . qq("bounds":{"x":10,"y":150,"w":60,"h":24},"path":["Document"],"x":40,"y":162})
        . qq(],"truncated":"nodes");
}

# The window this fake just bound, exactly as the helper answers one: what it
# bound (labels, never keys), whose code it is, the mode it was bound in, by which
# methods it can be reached, whether its accessibility window was bound, and for a
# visual binding a first observation of that window alone. A semantic binding is
# its controls alone: nothing captured, no observation.
sub target_body {
    my ($mode) = @_;
    my $bound = qq("target_id":"t$TARGET_SEQ","target_generation":$TARGET_SEQ,)
        . qq("window_id":7,"app":"Fixture","title":"Fixture window","identity":null,)
        . qq("target_mode":"$mode",);

    return $bound . qq("methods":["ax"],"ax_binding":"bound","children":[]) if $mode eq 'semantic';

    my $methods = ($AX_BINDING eq 'bound')
        ? '["foreground_hid","ax"]'
        : '["foreground_hid"]';

    return $bound
        . qq("methods":$methods,"ax_binding":"$AX_BINDING"$CHILDREN,)
        . observation('image')
        . qq(,"data":"cG5n","mime":"image/png","width":100,"height":80,)
        . qq("region":{"x":0,"y":0,"w":100,"h":80});
}

# The windows on screen, each with the identity its process proves (none here). A
# listing for a semantic binding reads the window server alone: no row placed, no
# observation minted.
sub windows_body {
    my ($semantic) = @_;
    my $row = qq({"id":7,"app":"Fixture","title":"Fixture window","focused":true,"identity":null);
    return qq("windows":[$row}]) if $semantic;
    return observation('semantic') . qq(,"windows":[$row,"region":{"x":0,"y":0,"w":100,"h":80}}]);
}

sub request {
    my ($id, $action, $line) = @_;

    return if refuse_addressing($id, $action, $line);

    # v11: binding and unbinding dispatch nothing, so they carry no receipt.
    if ($action eq 'select_target') {
        # The helper takes an INTEGER window id and nothing else: there is no
        # "desktop" window, there is the absence of a target.
        unless ($line =~ /"window_id":\s*\d+/) {
            print qq({"type":"response",) . envelope($id)
                . qq(,"ok":false,"error":"invalid_argument",)
                . qq("detail":"select_target needs window_id"}\n);
            return;
        }
        # v13: the mode is named every time, never defaulted.
        my ($mode) = $line =~ /"mode":"(semantic|visual)"/;
        if (!defined $mode) {
            bare_refusal($id, 'invalid_argument', 'select_target needs mode: semantic or visual');
            return;
        }
        if ($mode eq 'semantic' && $line =~ /"display":\d/) {
            bare_refusal($id, 'invalid_argument', 'a semantic selection names no display');
            return;
        }
        if (!binds_in($mode)) { unbound_mode($id, $mode); return; }
        if ($mode eq 'semantic' && $AX_BINDING ne 'bound') {
            bare_refusal($id, 'ax_binding_unavailable',
                'Fixture — Fixture window: the application listed no accessibility windows '
                . '(unavailable): the Accessibility grant may be missing, or the application '
                . 'is still starting or not answering; select it again once it answers');
            return;
        }
        if ($TARGET_ERROR) {
            print qq({"type":"response",) . envelope($id)
                . qq(,"ok":false,"error":"$TARGET_ERROR",)
                . qq("detail":"the fake sidecar refused the binding"}\n);
            return;
        }
        $TARGET_SEQ++;
        $BOUND = 1;
        $TARGET_MODE = $mode;
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,) . target_body($mode) . qq(}\n);
        return;
    }
    if ($action eq 'release_target') {
        # Idempotent, and a no-op when there was none: releasing nothing is what
        # the caller asked for either way, so it says so rather than refusing.
        my $released = $BOUND ? 'true' : 'false';
        $BOUND = 0;
        undef $TARGET_MODE;
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,"released":$released}\n);
        return;
    }

    # An accessibility action reports what IT observed; a pointer action addressed
    # by a reference still went out over the pointer, so it keeps the HID receipt.
    # The PAYLOADS are the helper's exactly — a press answers a bare ack, and a
    # set_value answers `verified` plus what the field holds NOW, withheld for a
    # secure field whose value is never read back rather than published as a row
    # of bullets. A fake that invented `pressed`/`value_set` keys would let this
    # side come to depend on fields the helper never sends.
    if ($action eq 'press') {
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,) . element_after('button', 'Save', 'true', undef) . qq(,)
            . ax_receipt('not_observed', mode_for($line)) . qq(}\n);
        return;
    }
    if ($action eq 'set_value') {
        my ($reference) = $line =~ /"element_ref":"([^"]*)"/;
        my ($value)     = $line =~ /"value":"([^"]*)"/;
        $value = '' unless defined $value;
        my $secure    = ($reference eq 'e3');
        my $effect    = $secure ? 'not_observed' : 'verified';
        my $verified  = $secure ? 'false' : 'true';
        my $read_back = $secure ? '' : qq("value":"$value",);
        # A secure control's value is never read back, so its `element_after`
        # carries none either — the same withholding, on both halves of the frame.
        my $after = $secure
            ? element_after('textfield', 'Password', 'true', undef)
            : element_after('textfield', 'Search', 'true', $value);
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,"verified":$verified,$read_back$after,)
            . ax_receipt($effect, mode_for($line)) . qq(}\n);
        return;
    }

    if ($action eq 'windows') {
        my $semantic = $line =~ /"mode":"semantic"/;
        if ($semantic && $line =~ /"display":\d/) {
            bare_refusal($id, 'invalid_argument', 'a semantic windows listing names no display');
            return;
        }
        if ($semantic && !binds_in('semantic')) { unbound_mode($id, 'semantic'); return; }
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,) . windows_body($semantic) . qq(}\n);
        return;
    }

    if ($PRODUCES{$action}) {
        my $kind = $action eq 'elements' ? 'semantic' : 'image';
        my $body = ($kind eq 'image')
            ? qq("data":"cG5n","mime":"image/png","width":100,"height":80)
            : elements_body();
        # A semantic binding places no control it lists.
        if (names_bound($line) && $TARGET_MODE eq 'semantic') {
            $body =~ s/"bounds":\{[^}]*\},//g;
            $body =~ s/,"x":\d+,"y":\d+//g;
        }
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,) . noted_for($line) . observation($kind) . qq(,$body}\n);
        return;
    }

    if ($action eq 'hello') {
        # hello answers through the SAME envelope as every other response, so it
        # carries the session generation as well as the boot one.
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,"protocol_version":$proto,)
            . qq("compux_version":"0.0.0-fake","actions":[],)
            . qq("capabilities":{"input_methods":["foreground_hid"],)
            . qq("capture_methods":["display","window"],)
            . qq("targets":$TARGETS,"target_modes":$TARGET_MODES,"indicator":"$INDICATOR",)
            . qq("controls":["pause","resume","release"]}}\n);
    }
    elsif ($action eq 'idle_ms') {
        # v11: `front_is_target` rides the idle reading, so a caller can tell the
        # person working in THIS window from the person working elsewhere.
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,"idle_ms":10000,"front_is_target":$FRONT}\n);
    }
    elsif ($action eq 'hang')  { sleep 10; }
    elsif ($action eq 'boom')  { exit 7; }
    elsif ($action eq 'defer') { $deferred = $id; }
    elsif ($action eq 'late')  { $late = $id; }
    elsif ($action eq 'refuse') {
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":false,"error":"paused","detail":"a pause is installed",)
            . receipt("not_sent") . qq(}\n);
    }
    elsif ($action eq 'no_receipt') {
        print qq({"type":"response",) . envelope($id) . qq(,"ok":true,"pong":true}\n);
    }
    elsif ($action eq 'cancel_check') {
        # The input went out in full and the settle was cancelled under it, so the
        # frame is a refusal whose receipt says `sent` and carries NO check. The
        # helper is honest about both halves; so is this.
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":false,"error":"cancelled","detail":"the settle was cancelled",)
            . receipt('sent') . qq(}\n);
    }
    elsif ($READ_ONLY{$action}) {
        print qq({"type":"response",) . envelope($id) . qq(,"ok":true,"pong":true}\n);
    }
    else {
        # A mutating success answers the evidence its request asked for, and always
        # says which evidence that was.
        my $kind = requested_check($line);
        my $body = ($kind eq 'image') ? ',' . check_image() : '';
        print qq({"type":"response",) . envelope($id)
            . qq(,"ok":true,"pong":true$body,) . receipt('sent', $kind, mode_for($line)) . qq(}\n);
    }
}

while (my $line = <STDIN>) {
    my ($type)   = $line =~ /"type":"([^"]*)"/;
    my ($id)     = $line =~ /"request_id":"([^"]*)"/;
    my ($action) = $line =~ /"action":"([^"]*)"/;
    $type   = '' unless defined $type;
    $id     = '' unless defined $id;
    $action = '' unless defined $action;

    if ($type eq 'control') { control($id, $action); next; }

    # The lapsed request's answer goes out first, carrying its own id.
    if (defined $late) {
        print qq({"type":"response",) . envelope($late) . qq(,"ok":true,"late":true}\n);
        undef $late;
    }
    request($id, $action, $line);
}
