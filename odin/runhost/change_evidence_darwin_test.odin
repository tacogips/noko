#+test
#+build darwin
package runhost

import "core:sys/posix"
import "core:testing"
import cr "../commandrun"

@(test)
change_snapshot_private_root_and_absent_leaf :: proc(t: ^testing.T) {
	path,storage_path: [posix.PATH_MAX+1]u8
	root := fixture_store(t,&path,"/rh-change-XXXXXX")
	storage := fixture_store(t,&storage_path,"/rh-change-store-XXXXXX")
	defer _ = posix.rmdir(cstring(&path[0]))
	defer _ = posix.rmdir(cstring(&storage_path[0]))
	fd,device,inode,status := walk_root(root)
	if !testing.expect_value(t,status,st_none()) {return}
	defer close_fd(fd)
	store,store_device,store_inode,store_status := walk_root(storage)
	if !testing.expect_value(t,store_status,st_none()) {return}
	defer close_fd(store)
	slot, err := new(Change_Slot,context.allocator)
	if !testing.expect(t,err == nil) {return}
	defer free(slot,context.allocator)
	w := Change_Workspace{root = root,identity = {device,inode},storage = {store_device,store_inode}}
	budget: Change_Budget
	_ = change_snapshot(w,{"missing"},&slot.before,slot.chunk[:],&budget,posix.FD(store))
	testing.expect_value(t,budget.reason,cr.Change_Reason.Complete)
	testing.expect_value(t,slot.before.n_files,0)
	budget = {}
	_ = change_snapshot(w,{"missing/last"},&slot.before,slot.chunk[:],&budget,posix.FD(store))
	testing.expect_value(t,budget.reason,cr.Change_Reason.Unstable)
	budget = {}
	w.storage = w.identity
	_ = change_snapshot(w,{"missing"},&slot.before,slot.chunk[:],&budget,posix.FD(fd))
	testing.expect_value(t,budget.reason,cr.Change_Reason.Policy)
	budget = {}
	w.identity.inode = 0
	_ = change_snapshot(w,{"missing"},&slot.before,slot.chunk[:],&budget,posix.FD(store))
	testing.expect_value(t,budget.reason,cr.Change_Reason.Binding)
}

@(test)
change_budget_charges_the_last_permitted_work :: proc(t: ^testing.T) {
	b := Change_Budget{operations = CHANGE_OPS-1, entries = CHANGE_ENTRIES-1}
	testing.expect(t,change_tick(&b) && b.operations == CHANGE_OPS)
	testing.expect(t,change_entry(&b) && b.entries == CHANGE_ENTRIES)
	testing.expect(t,!change_tick(&b) && b.reason == .Limit)
	b.reason = .Complete
	testing.expect(t,!change_entry(&b) && b.reason == .Limit)
}

@(test)
change_snapshot_releases_descriptors_at_each_fault :: proc(t: ^testing.T) {
	path,storage_path: [posix.PATH_MAX+1]u8
	root := fixture_store(t,&path,"/rh-change-fault-XXXXXX")
	storage := fixture_store(t,&storage_path,"/rh-change-fault-store-XXXXXX")
	defer _ = posix.rmdir(cstring(&path[0]))
	defer _ = posix.rmdir(cstring(&storage_path[0]))
	fd,device,inode,status := walk_root(root)
	if !testing.expect_value(t,status,st_none()) {return}
	defer close_fd(fd)
	store,store_device,store_inode,store_status := walk_root(storage)
	if !testing.expect_value(t,store_status,st_none()) {return}
	defer close_fd(store)
	if !testing.expect(t,posix.mkdirat(posix.FD(fd),"sub",{.IRUSR,.IWUSR,.IXUSR}) == .OK) {return}
	defer _ = posix.unlinkat(posix.FD(fd),"sub",{.REMOVEDIR})
	sub := posix.openat(posix.FD(fd),"sub",{.DIRECTORY,.NOFOLLOW,.CLOEXEC})
	if !testing.expect(t,sub >= 0) {return}
	defer _ = posix.close(sub)
	file := posix.openat(sub,"file",{.CREAT,.EXCL,.WRONLY,.CLOEXEC},{.IRUSR,.IWUSR})
	if !testing.expect(t,file >= 0) {return}
	defer _ = posix.unlinkat(sub,"file",{})
	value := [1]u8{7}
	n := posix.write(file,&value[0],1)
	closed := posix.close(file)
	if !testing.expect(t,n == 1 && closed == .OK) {return}
	slot,err := new(Change_Slot,context.allocator)
	if !testing.expect(t,err == nil) {return}
	defer free(slot,context.allocator)
	w := Change_Workspace{root = root,cwd = "sub",identity = {device,inode},storage = {store_device,store_inode}}
	baseline: Change_Budget
	_ = change_snapshot(w,{"sub"},&slot.before,slot.chunk[:],&baseline,posix.FD(store))
	if !testing.expect(t,baseline.reason == .Complete && baseline.fault_calls > 0 && slot.before.n_files == 1) {return}
	count_open :: proc() -> (n: int) {
		for fd in 0 ..< 1024 {
			if posix.fcntl(posix.FD(fd),.GETFD) >= 0 {n += 1}
		}
		return
	}
	open := count_open()
	for at in 1 ..= baseline.fault_calls {
		injected := Change_Budget{fault_at = at}
		_ = change_snapshot(w,{"sub"},&slot.before,slot.chunk[:],&injected,posix.FD(store))
		testing.expectf(t,injected.reason == .IO,"snapshot descriptor operation %d returned %v",at,injected.reason)
		testing.expect_value(t,count_open(),open)
	}
}
