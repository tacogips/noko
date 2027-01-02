#+build darwin
package macdesk

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import desk_system "system:System"

@(private)
foreign desk_system {
	@(link_name = "pthread_main_np")
	desk_main_thread :: proc "c" () -> i32 ---
}

@(private)
Desk_Object :: ^NS.Object

@(private)
desk_class :: proc "contextless" (name: cstring) -> Desk_Object {
	return Desk_Object(ObjC.objc_getClass(name))
}

@(private)
desk_string :: proc "contextless" (text: string) -> Desk_Object {
	obj := intrinsics.objc_send(Desk_Object, desk_class("NSString"), "alloc")
	ptr := raw_data(text)
	if len(text) == 0 {ptr = raw_data(string(" "))}
	return intrinsics.objc_send(Desk_Object, obj, "initWithBytes:length:encoding:", ptr, uint(len(text)), uint(4))
}
