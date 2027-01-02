package workflowconvert

// Memory that is returned as a whole: one workflow's work, or one step's.

import "core:mem"

// The largest alignment a request may ask for. A map asks for a cache line.
@(private)
SCRATCH_MAX_ALIGNMENT :: 4096

// Kept directly in front of the bytes handed out, inside the same backing
// block, so tracking a block costs no request. A block is in two structures
// rooted in its Scratch: a list, for constant time unlink and linear release,
// and a digital search tree over the address of its bytes, which alone decides
// whether a pointer belongs here.
@(private)
Block :: struct {
	prev, next: ^Block,
	child:      [2]^Block, // chosen by one address bit for each level
	base:       rawptr, // what backing returned
	size:       int, // of the whole backing block
}

// Every address handed out is a multiple of this power of two, so these low
// bits say nothing and the tree starts above them.
@(private = "file")
SCRATCH_ADDRESS_SHIFT :: uint(3)
#assert(align_of(Block) == 1 << SCRATCH_ADDRESS_SHIFT)

// Every request reaches backing once, so a failing or bounded backing sees each
// one. Each block has one owner, the Scratch that lists it, until it is returned.
@(private)
Scratch :: struct {
	backing:    mem.Allocator,
	head, root: ^Block, // lifetime: blocks live until freed or released here
	requests:   int, // successful and refused allocations asked of backing
}

@(private)
scratch_make :: proc "contextless" (backing: mem.Allocator) -> Scratch {
	return {backing = backing}
}

// A resize allocates, copies and frees, so a failure leaves the old block valid.
// A pointer given back that is not a live block of this scratch is only compared:
// nothing near it is read, and it stays with its owner. Each walk of the tree
// reads at most one header for each address bit, whatever the number of live
// blocks: free walks to find the block and down to a leaf to replace it, and
// resize also walks to add the new one. Resize then copies the readable bytes,
// at most min(old_size, size), an owned block's also clamped to its own.
@(private)
scratch_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Scratch)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return scratch_alloc(s, mode, size, alignment, location)
	case .Resize, .Resize_Non_Zeroed:
		// Looked up once: adding the new block moves no block already in the tree.
		slot := scratch_slot(s, old_memory)
		bytes: []u8
		if size != 0 {
			alloc_mode: mem.Allocator_Mode = .Alloc if mode == .Resize else .Alloc_Non_Zeroed
			err: mem.Allocator_Error
			bytes, err = scratch_alloc(s, alloc_mode, size, alignment, location)
			if err != nil {
				return nil, err
			}
			if old_memory != nil {
				// A foreign old block is copied over the range its caller declares.
				kept := min(old_size, size)
				if slot != nil {
					block := slot^
					kept = min(kept, block.size - int(uintptr(old_memory) - uintptr(block.base)))
				}
				mem.copy(raw_data(bytes), old_memory, kept)
			}
		}
		if slot != nil {
			scratch_return(s, scratch_detach(s, slot), location)
		}
		return bytes, nil
	case .Free:
		scratch_free(s, old_memory, location)
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

@(private)
scratch_alloc :: proc(s: ^Scratch, mode: mem.Allocator_Mode, size, alignment: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	if size < 0 || alignment < 0 || alignment > SCRATCH_MAX_ALIGNMENT || alignment & (alignment - 1) != 0 {
		return nil, .Invalid_Argument
	}
	if size == 0 {
		return nil, nil
	}
	align := max(alignment, align_of(Block))
	// The bytes start at the first aligned offset past the header.
	offset := (size_of(Block) + align - 1) / align * align
	if size > max(int) - offset {
		return nil, .Out_Of_Memory
	}
	total := offset + size
	s.requests += 1
	bytes, err := s.backing.procedure(s.backing.data, mode, total, align, nil, 0, location)
	if err != nil {
		return nil, err
	}
	if raw_data(bytes) == nil {
		return nil, .Out_Of_Memory
	}
	base := raw_data(bytes)
	user := rawptr(uintptr(base) + uintptr(offset))
	block := (^Block)(uintptr(user) - size_of(Block))
	block^ = {next = s.head, base = base, size = total}
	if s.head != nil {
		s.head.prev = block
	}
	s.head = block
	scratch_index(s, block)
	return mem.byte_slice(user, size), nil
}

// The address of the bytes of a block, the key of the tree.
@(private = "file")
scratch_address :: proc "contextless" (block: ^Block) -> uintptr {
	return uintptr(block) + size_of(Block)
}

@(private = "file")
scratch_branch :: proc "contextless" (address: uintptr, depth: uint) -> uintptr {
	return (address >> (SCRATCH_ADDRESS_SHIFT + depth)) & 1
}

// Live blocks have distinct addresses, so the path of one ends before the
// address bits do.
@(private = "file")
scratch_index :: proc "contextless" (s: ^Scratch, block: ^Block) {
	address := scratch_address(block)
	slot := &s.root
	for depth := uint(0); slot^ != nil; depth += 1 {
		slot = &slot^.child[scratch_branch(address, depth)]
	}
	slot^ = block
}

// The link that holds the live block whose bytes start at pointer, or nil. Only
// headers of blocks already in the tree are read.
@(private = "file")
scratch_slot :: proc "contextless" (s: ^Scratch, pointer: rawptr) -> ^^Block {
	if pointer == nil {
		return nil
	}
	address := uintptr(pointer)
	slot := &s.root
	for depth := uint(0); slot^ != nil; depth += 1 {
		if scratch_address(slot^) == address {
			return slot
		}
		slot = &slot^.child[scratch_branch(address, depth)]
	}
	return nil
}

// Takes the block at slot out of the tree and the list. A leaf below it shares
// its path, so it can take its place.
@(private = "file")
scratch_detach :: proc "contextless" (s: ^Scratch, slot: ^^Block) -> ^Block {
	block := slot^
	lowest := slot
	for {
		if lowest^.child[0] != nil {
			lowest = &lowest^.child[0]
		} else if lowest^.child[1] != nil {
			lowest = &lowest^.child[1]
		} else {
			break
		}
	}
	leaf := lowest^
	lowest^ = nil
	if leaf != block {
		leaf.child = block.child
		slot^ = leaf
	}
	if block.prev != nil {
		block.prev.next = block.next
	} else {
		s.head = block.next
	}
	if block.next != nil {
		block.next.prev = block.prev
	}
	return block
}

@(private)
scratch_free :: proc(s: ^Scratch, pointer: rawptr, location := #caller_location) {
	slot := scratch_slot(s, pointer)
	if slot != nil {
		scratch_return(s, scratch_detach(s, slot), location)
	}
}

// Gives one block that is in neither structure back with its own base and size.
@(private)
scratch_return :: proc(s: ^Scratch, block: ^Block, location := #caller_location) {
	base, size := block.base, block.size
	_, _ = s.backing.procedure(s.backing.data, .Free, 0, 0, base, size, location)
}

@(private)
scratch_release :: proc(s: ^Scratch) {
	block := s.head
	s.head, s.root = nil, nil
	for block != nil {
		next := block.next
		scratch_return(s, block)
		block = next
	}
}
