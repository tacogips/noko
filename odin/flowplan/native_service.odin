package flowplan

native_service_operation :: proc(op: Native_Op) -> bool {
	return op == .Wrike || op == .Resend || op == .DocumentOCR || native_productivity_operation(op)
}

// Saved productivity dispatch requires the exact service binding sampled at admission.
native_productivity_operation :: proc(op: Native_Op) -> bool {
	switch op {
	case .Docs, .Sheets, .Drive, .Calendar, .Gmail_Action: return true
	case .Invalid, .Public_Search, .Public_Page, .Home_State, .Home_States, .Home_Config, .Home_Service,
	     .Google_Service, .Gmail_Collect, .Gmail_Resume, .Gmail_Draft_Create, .Wrike, .Resend, .DocumentOCR:
		return false
	}
	return false
}

@(private)
lower_native_wrike :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	return lower_wrike(s, obj)
}

@(private)
native_wrike_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	record, ok := operands^.(Wrike_Record)
	if !ok {return nil}
	view := project_wrike(b, record)
	if _, valid := wrike_selection(view); !valid {return nil}
	return view
}

@(private)
lower_native_resend :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	return lower_resend(s, obj)
}

@(private)
native_resend_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	record, ok := operands^.(Resend_Record)
	if !ok {return nil}
	view := resend_view(b, record)
	if !resend_view_valid(view) {return nil}
	return view
}

@(private)
lower_native_documentocr :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	return lower_documentocr_record(s, obj)
}

@(private)
native_documentocr_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	record, ok := operands^.(DocumentOCR_Record)
	if !ok {return nil}
	view, valid := documentocr_view_record(b, record)
	if !valid {return nil}
	return view
}
