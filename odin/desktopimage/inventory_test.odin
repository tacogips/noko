#+test
package desktopimage

import dd "../desktopdelivery"
import "core:testing"

@(test)
image_inventory_exact_paths_bytes_and_modes :: proc(t: ^testing.T) {
	f := manifest_fixture(t)
	layout, frozen := f.authority.policy.app_layout, f.fresh.inventory
	// A second walk may enumerate in another order or on another device.
	reversed := frozen.members
	for i in 0 ..< len(reversed)/2 {
		end := len(reversed) - 1 - i
		reversed[i], reversed[end] = reversed[end], reversed[i]
	}
	other, err := freeze_inventory(&f.stage, layout, reversed[:], nil)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, other, frozen)

	for i in 0 ..< 12 {
		nodes := frozen.members
		walk := nodes[:]
		want := dd.Error.Membership
		switch i {
		case 0: walk = walk[1:] // No app root.
		case 1: nodes[11] = nodes[2] // Duplicate ticket instead of native seal.
		case 2: nodes[2].path = "Contents/coderesources"
		case 3: nodes[11].path = "Contents/_codesignature/CodeResources"
		case 4: nodes[2].mode = 0o755
		case 5: nodes[11].length = 0
		case 6: nodes[3].digest = {0 = 0x88}; want = .Pin
		case 7: nodes[9].length += 1; want = .Pin
		case 8: nodes[7].length = dd.MAX_IMAGE_BYTES + 1
		case 9: nodes[6].role = .Storage
		case 10: nodes[0].digest = {0 = 0x89}
		case 11: nodes[5].path = "Contents/MacOS/extra"
		}
		got, failure := freeze_inventory(&f.stage, layout, walk, nil)
		testing.expectf(t, failure == want && got == (Final_Inventory{}), "walk %d: %v", i, failure)
	}
	changed := frozen.members
	changed[6].length += 1
	changed[6].digest = {0 = 0x90}
	other, err = freeze_inventory(&f.stage, layout, changed[:], nil)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect(t, other != frozen)
}

@(test)
image_inventory_exact_ticket_representation :: proc(t: ^testing.T) {
	f := manifest_fixture(t, .Attribute)
	layout, frozen := f.authority.policy.app_layout, f.fresh.inventory
	walk := frozen.members[:int(frozen.count)]
	attrs := [2]Inventory_Attribute{frozen.attribute, frozen.attribute}
	for i in 0 ..< 7 {
		l := layout
		a := attrs
		observed := a[:1]
		want := dd.Error.Metadata
		switch i {
		case 0: observed = nil
		case 1: observed = a[:]
		case 2: a[0].name = "other.ticket"
		case 3: a[0].path = "Contents/Info.plist"
		case 4: a[0].digest = {}
		case 5: a[0].length = dd.MAX_RECORD_BYTES + 1
		case 6: l.ticket = App_Ticket_Layout(127); want = .Unsupported
		}
		result, err := freeze_inventory(&f.stage, l, walk, observed)
		testing.expectf(t, err == want && result == (Final_Inventory{}), "ticket %d: %v", i, err)
	}
	a := attrs[:1]
	a[0].digest = {0 = 0x77}
	other, err := freeze_inventory(&f.stage, layout, walk, a)
	testing.expect_value(t, err, dd.Error.None)
	first, first_error := inventory_subject(&f.stage, layout, &frozen)
	second, second_error := inventory_subject(&f.stage, layout, &other)
	testing.expect_value(t, first_error, dd.Error.None)
	testing.expect_value(t, second_error, dd.Error.None)
	testing.expect(t, first != second)

	file := manifest_fixture(t)
	_, extra := freeze_inventory(&file.stage, file.authority.policy.app_layout,
		file.fresh.inventory.members[:], a)
	testing.expect_value(t, extra, dd.Error.Metadata)
}
