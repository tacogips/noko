#+build darwin
#+private
package appshell

import macdesk "../macdesk"

native_passkey_available :: macdesk.passkey_available

native_passkey_desk :: Passkey_Desk {
	available = native_passkey_available,
	start = macdesk.passkey_start,
	ready = macdesk.passkey_ready,
	take = macdesk.passkey_take,
	cancel = macdesk.passkey_cancel,
}
