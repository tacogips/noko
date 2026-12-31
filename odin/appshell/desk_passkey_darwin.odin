#+build darwin
package appshell

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import CF "core:sys/darwin/CoreFoundation"
import ObjC "core:sys/darwin/ObjectiveC"
import Sec "core:sys/darwin/Security"
import "core:time"
import au "../authusers"
import sc "../serviceclient"
import wa "../webauth"
import window "../../vendor/emaki/odin/gekko/window"

foreign import authentication_services "system:AuthenticationServices.framework"

@(private)
foreign authentication_services {
	@(link_name = "ASAuthorizationPublicKeyCredentialUserVerificationPreferenceRequired")
	passkey_required: Desk_Object
}

// AuthenticationServices performs its own associated-domains authorization
// before requesting a credential. The entitlement is an independent local
// prerequisite. It never comes from the connection profile or the server.
@(private)
native_passkey_available :: proc(user: rawptr, w: ^window.Window, origin: string) -> bool {
	rp := wa.rp_id_of(origin)
	if desk_main_thread() != 1 || w == nil || window.native_window(w) == nil || !sc.canonical_origin(origin) ||
	   rp == "localhost" || !strings.contains(rp, ".") ||
	   len(origin) != len("https://") + len(rp) || !strings.has_prefix(origin, "https://") ||
	   desk_class("ASAuthorizationPlatformPublicKeyCredentialProvider") == nil ||
	   desk_class("ASAuthorizationController") == nil || passkey_required == nil {return false}
	if !intrinsics.objc_send(bool, desk_class("ASAuthorizationController"), "instancesRespondToSelector:", ObjC.sel_registerName("cancel")) {return false}
	task := Sec.SecTaskCreateFromSelf(nil)
	if task == nil {return false}
	defer CF.Release(CF.TypeRef(task))
	name := CF.StringCreateWithCString(nil, "com.apple.developer.associated-domains", CF.StringEncoding(134217984))
	if name == nil {return false}
	defer CF.Release(CF.TypeRef(name))
	values := Sec.SecTaskCopyValueForEntitlement(task, name, nil)
	if values == nil {return false}
	defer CF.Release(values)
	if CF.GetTypeID(values) != CF.ArrayGetTypeID() {return false}
	buf: [len("webcredentials:") + au.MAX_HOST_BYTES]u8
	n := copy(buf[:], "webcredentials:")
	n += copy(buf[n:], rp)
	value := desk_string(string(buf[:n]))
	if value == nil {return false}
	defer intrinsics.objc_send(nil, value, "release")
	return intrinsics.objc_send(bool, Desk_Object(values), "containsObject:", value)
}

// Main-thread only. The delegate object lives for the process. Late callbacks
// can reach it, but can never reach a retired controller, assertion or window.
@(private)
Passkey_Turn :: struct {
	delegate, controller, anchor: Desk_Object,
	ticket, next: u64,
	ready: bool,
	error: sc.Error,
	assertion: sc.Assertion,
}

@(private)
passkey_turn: Passkey_Turn

@(private)
passkey_anchor :: proc "c" (self: Desk_Object, sel: ObjC.SEL, controller: Desk_Object) -> Desk_Object {
	context = runtime.default_context()
	return passkey_turn.anchor if desk_main_thread() == 1 && controller == passkey_turn.controller else nil
}

@(private)
load_data :: proc(obj: Desk_Object, dst: []u8) -> int {
	if obj == nil {return 0}
	n := intrinsics.objc_send(uint, obj, "length")
	bytes := intrinsics.objc_send([^]u8, obj, "bytes")
	if n == 0 || n > uint(len(dst)) || bytes == nil {return 0}
	return copy(dst, bytes[:int(n)])
}

@(private)
passkey_success :: proc "c" (self: Desk_Object, sel: ObjC.SEL, controller, authorization: Desk_Object) {
	context = runtime.default_context()
	if desk_main_thread() != 1 {return}
	t := &passkey_turn
	if controller == nil || controller != t.controller || t.ready {return}
	t.error = .Unavailable
	defer t.ready = true
	credential := intrinsics.objc_send(Desk_Object, authorization, "credential")
	cls := desk_class("ASAuthorizationPlatformPublicKeyCredentialAssertion")
	if cls == nil || credential == nil || !intrinsics.objc_send(bool, credential, "isKindOfClass:", cls) {return}
	a := &t.assertion
	a.id_n = load_data(intrinsics.objc_send(Desk_Object, credential, "credentialID"), a.id[:])
	a.client_n = load_data(intrinsics.objc_send(Desk_Object, credential, "rawClientDataJSON"), a.client[:])
	a.authenticator_n = load_data(intrinsics.objc_send(Desk_Object, credential, "rawAuthenticatorData"), a.authenticator[:])
	a.signature_n = load_data(intrinsics.objc_send(Desk_Object, credential, "signature"), a.signature[:])
	a.handle_n = load_data(intrinsics.objc_send(Desk_Object, credential, "userID"), a.handle[:])
	if a.id_n > 0 && a.client_n > 0 && a.authenticator_n >= 37 && a.signature_n > 0 && a.handle_n == len(a.handle) {
		t.error = .None
	}
}

@(private)
passkey_failure :: proc "c" (self: Desk_Object, sel: ObjC.SEL, controller, error: Desk_Object) {
	context = runtime.default_context()
	if desk_main_thread() != 1 {return}
	t := &passkey_turn
	if controller == nil || controller != t.controller || t.ready {return}
	code := intrinsics.objc_send(int, error, "code")
	t.error = .Denied if code == 1001 else .Unavailable // ASAuthorizationErrorCanceled
	t.ready = true
}

@(private)
make_passkey_delegate :: proc() -> bool {
	t := &passkey_turn
	if t.delegate != nil {return true}
	cls := ObjC.objc_getClass("NokoPasskeyDelegate")
	if cls == nil {
		cls = ObjC.objc_allocateClassPair(ObjC.objc_getClass("NSObject"), "NokoPasskeyDelegate", 0)
		if cls == nil {return false}
		if !ObjC.class_addMethod(cls, ObjC.sel_registerName("presentationAnchorForAuthorizationController:"), auto_cast passkey_anchor, "@@:@") ||
		   !ObjC.class_addMethod(cls, ObjC.sel_registerName("authorizationController:didCompleteWithAuthorization:"), auto_cast passkey_success, "v@:@@") ||
		   !ObjC.class_addMethod(cls, ObjC.sel_registerName("authorizationController:didCompleteWithError:"), auto_cast passkey_failure, "v@:@@") {
			ObjC.objc_disposeClassPair(cls)
			return false
		}
		protocols := [?]cstring{"ASAuthorizationControllerDelegate", "ASAuthorizationControllerPresentationContextProviding"}
		for name in protocols {
			p := ObjC.objc_getProtocol(name)
			if p == nil || !ObjC.class_addProtocol(cls, p) {
				ObjC.objc_disposeClassPair(cls)
				return false
			}
		}
		ObjC.objc_registerClassPair(cls)
	}
	t.delegate = intrinsics.objc_send(Desk_Object, Desk_Object(cls), "new")
	return t.delegate != nil
}

@(private)
native_passkey_start :: proc(user: rawptr, w: ^window.Window, input: ^sc.Passkey_Request) -> u64 {
	if desk_main_thread() != 1 {return 0}
	t := &passkey_turn
	origin := au.origin_text(&input.origin)
	if t.controller != nil || t.next == max(u64) || time.tick_diff(time.tick_now(), input.deadline) <= 0 ||
	   !native_passkey_available(user, w, origin) || !make_passkey_delegate() {return 0}
	rp := desk_string(wa.rp_id_of(origin))
	if rp == nil {return 0}
	defer intrinsics.objc_send(nil, rp, "release")
	provider := intrinsics.objc_send(Desk_Object, desk_class("ASAuthorizationPlatformPublicKeyCredentialProvider"), "alloc")
	provider = intrinsics.objc_send(Desk_Object, provider, "initWithRelyingPartyIdentifier:", rp)
	if provider == nil {return 0}
	defer intrinsics.objc_send(nil, provider, "release")
	challenge := intrinsics.objc_send(Desk_Object, desk_class("NSData"), "dataWithBytes:length:", &input.challenge[0], uint(len(input.challenge)))
	if challenge == nil {return 0}
	request := intrinsics.objc_send(Desk_Object, provider, "createCredentialAssertionRequestWithChallenge:", challenge)
	if request == nil {return 0}
	intrinsics.objc_send(nil, request, "setUserVerificationPreference:", passkey_required)
	requests := intrinsics.objc_send(Desk_Object, desk_class("NSArray"), "arrayWithObject:", request)
	if requests == nil {return 0}
	controller := intrinsics.objc_send(Desk_Object, desk_class("ASAuthorizationController"), "alloc")
	controller = intrinsics.objc_send(Desk_Object, controller, "initWithAuthorizationRequests:", requests)
	if controller == nil {return 0}
	t.anchor = Desk_Object(window.native_window(w))
	_ = intrinsics.objc_send(Desk_Object, t.anchor, "retain")
	t.next += 1
	t.ticket, t.controller = t.next, controller
	intrinsics.objc_send(nil, controller, "setDelegate:", t.delegate)
	intrinsics.objc_send(nil, controller, "setPresentationContextProvider:", t.delegate)
	intrinsics.objc_send(nil, controller, "performRequests")
	return t.ticket
}

@(private)
retire_passkey :: proc(cancel: bool) {
	t := &passkey_turn
	controller, anchor := t.controller, t.anchor
	t.ticket, t.ready, t.controller, t.anchor = 0, false, nil, nil
	mem.zero_explicit(&t.assertion, size_of(t.assertion))
	intrinsics.objc_send(nil, controller, "setDelegate:", Desk_Object(nil))
	intrinsics.objc_send(nil, controller, "setPresentationContextProvider:", Desk_Object(nil))
	if cancel {intrinsics.objc_send(nil, controller, "cancel")}
	intrinsics.objc_send(nil, controller, "release")
	intrinsics.objc_send(nil, anchor, "release")
}

@(private)
native_passkey_ready :: proc(user: rawptr, ticket: u64) -> bool {
	return desk_main_thread() == 1 && ticket != 0 && ticket == passkey_turn.ticket && passkey_turn.ready
}

@(private)
native_passkey_take :: proc(user: rawptr, ticket: u64, out: ^sc.Assertion) -> (sc.Error, bool) {
	t := &passkey_turn
	if desk_main_thread() != 1 || ticket == 0 || ticket != t.ticket {return .Stale, true}
	if !t.ready {return .Unavailable, false}
	err := t.error
	if err == .None {out^ = t.assertion}
	retire_passkey(false)
	return err, true
}

@(private)
native_passkey_cancel :: proc(user: rawptr, ticket: u64) {
	if desk_main_thread() == 1 && ticket != 0 && ticket == passkey_turn.ticket {retire_passkey(true)}
}
