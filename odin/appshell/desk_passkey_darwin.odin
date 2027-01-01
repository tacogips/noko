#+build darwin
package appshell

import macdesk "../macdesk"

@(private)
native_passkey_available :: macdesk.passkey_available

@(private)
native_passkey_desk :: Passkey_Desk {
	available = native_passkey_available,
	start = macdesk.passkey_start,
	ready = macdesk.passkey_ready,
	take = macdesk.passkey_take,
	cancel = macdesk.passkey_cancel,
}
