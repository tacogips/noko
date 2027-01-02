#+build darwin
package main

import process "../../records/process"

// The command and its tests use the shared private owner protocol.
RECORDS_OWNER_MODE :: process.RECORDS_OWNER_MODE
RECORDS_OWNER_DIAG :: process.RECORDS_OWNER_DIAG
RO_MAX_MS :: process.RO_MAX_MS
RO_MAX_CONTROL :: process.RO_MAX_CONTROL
Records_Owner_Exit :: process.Records_Owner_Exit
Records_Owner_Error :: process.Records_Owner_Error
Records_Owner_Config :: process.Records_Owner_Config
Records_Owner_Result :: process.Records_Owner_Result
Records_Owner :: process.Records_Owner
ro_mode :: process.ro_mode
ro_scope_ok :: process.ro_scope_ok
ro_plain_root :: process.ro_plain_root
ro_bindings_ok :: process.ro_bindings_ok
ro_config_size :: process.ro_config_size
ro_encode_config :: process.ro_encode_config
ro_destroy_config :: process.ro_destroy_config
ro_decode_config :: process.ro_decode_config
ro_deadline :: process.ro_deadline
ro_left :: process.ro_left
ro_read_exact :: process.ro_read_exact
ro_write_all :: process.ro_write_all
ro_verify_directory :: process.ro_verify_directory
ro_layout_ok :: process.ro_layout_ok
records_owner_main :: process.records_owner_main
records_owner_self_path :: process.records_owner_self_path
ro_exe_ok :: process.ro_exe_ok
records_owner_start :: process.records_owner_start
records_owner_poll :: process.records_owner_poll
records_owner_take :: process.records_owner_take
records_owner_open_client :: process.records_owner_open_client
records_owner_stop :: process.records_owner_stop
ro_fcntl :: process.ro_fcntl
ro_waitpid :: process.ro_waitpid
ro_realpath :: process.ro_realpath
