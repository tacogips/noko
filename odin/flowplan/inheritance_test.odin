#+test
package flowplan

import "core:fmt"
import "core:testing"

@(test)
inheritance_slots :: proc(t: ^testing.T) {
	// Match the reviewed Lean vector and deliberately scramble the bases.
	layers := []Layer{
		{definition = {id="root"}, parent = {id="mid"}, entry = {id="work"},
		 nodes = []Declaration{{"work",9,10},{"tail",14,12}}, transitions = []Transition_Ref{{19,190}}},
		{definition = {id="old"}, entry = {id="seed"},
		 nodes = []Declaration{{"seed",22,20},{"work",24,21}},
		 steps = []Declaration{{"work",29,26}}, transitions = []Transition_Ref{{30,300},{36,360}}},
		{definition = {id="mid"}, parent = {id="old"}, steps = []Declaration{{"work",50,46}}},
	}
	m: Merged
	testing.expect_value(t,merge_layers(layers,80,&m).code,.None)
	testing.expect_value(t,m.depth,3)
	testing.expect_value(t,m.order[0],1)
	testing.expect_value(t,m.order[1],2)
	testing.expect_value(t,m.order[2],0)
	testing.expect_value(t,m.nodes.count,3)
	testing.expect_value(t,m.steps.count,1)
	testing.expect_value(t,m.entry.decl.id,"work")
	for name,i in ([]string{"seed","work","tail"}) {
		slot, ok := resolve_record(&m.nodes,name)
		testing.expect(t,ok && slot == u32(i))
	}
	testing.expect_value(t,m.nodes.rows[1].decl.token,10)
	testing.expect_value(t,m.nodes.rows[1].origin,Origin{0,0,9,.Nodes})
	testing.expect_value(t,m.steps.rows[0].origin,Origin{2,0,50,.Steps})
	testing.expect_value(t,m.edge_count,3)
	for token,i in ([]u32{30,36,19}) {testing.expect_value(t,m.transitions[i].token,token)}
}

@(test)
inheritance_precedence :: proc(t: ^testing.T) {
	layers := []Layer{
		{definition={"root",1,0},parent={"bad",5,1}},
		{definition={"root",21,2},parent={"root",25,3}},
	}
	m: Merged
	m.depth = 99
	err := merge_layers(layers,100,&m)
	testing.expect_value(t,err.code,.Duplicate_Id)
	testing.expect(t,err.at.offset == 21 && err.has_related && err.related.offset == 1)
	layers[1].definition.id = "base"
	testing.expect_value(t,merge_layers(layers,100,&m).code,.Missing_Parent)
	layers[0].parent.id = "base"
	err = merge_layers(layers,100,&m)
	testing.expect_value(t,err.code,.Inheritance_Cycle)
	testing.expect(t,err.at.offset == 25 && err.has_related && err.related.layer == 0)
	layers[0].parent = {}
	testing.expect_value(t,merge_layers(layers,100,&m).code,.Unused_Base)
	err = merge_layers(layers[:1],100,&m)
	testing.expect_value(t,err.code,.Missing_Field)
	testing.expect_value(t,err.at,Origin{offset=100,member=.Entry})
	layers[0].entry.id = "work"
	testing.expect_value(t,merge_layers(layers[:1],100,&m).at.member,.Nodes)
	layers[0].nodes = []Declaration{{"n",14,1}}
	testing.expect_value(t,merge_layers(layers[:1],100,&m).at.member,.Steps)
	testing.expect_value(t,m.depth,99)
}

@(test)
inheritance_capacity :: proc(t: ^testing.T) {
	ids: [128][8]u8
	nodes: [128]Declaration
	for &node,i in nodes {
		node.id = fmt.bprintf(ids[i][:],"n%d",i)
	}
	layers := []Layer{
		{definition={id="root"},parent={id="base"},nodes=[]Declaration{{"n127",50,7},{"n127",52,9}}},
		{definition={id="base"},nodes=nodes[:],steps=nodes[:1],entry={id="n0"}},
	}
	m: Merged
	err := merge_layers(layers,100,&m)
	testing.expect_value(t,err.code,.Duplicate_Id)
	testing.expect(t,err.at.offset == 52 && err.has_related && err.related.offset == 50)
	layers[0].nodes[1].id = "extra"
	err = merge_layers(layers,100,&m)
	testing.expect_value(t,err.code,.Count_Limit)
	testing.expect_value(t,err.at,Origin{0,1,52,.Nodes})
	testing.expect_value(t,m.depth,0)
	layers[0].nodes = layers[0].nodes[:1]
	testing.expect_value(t,merge_layers(layers,100,&m).code,.None)
	testing.expect_value(t,m.nodes.count,128)
	testing.expect_value(t,m.nodes.rows[127].decl.token,7)
}

// The merged transition cap reports the overflowing record's own byte offset,
// not a zero placeholder (review P2).
@(test)
inheritance_transition_capacity_offset :: proc(t: ^testing.T) {
	refs: [257]Transition_Ref
	for &ref, i in refs {ref = {u32(i), u32(1000+i)}}
	layers := []Layer{{definition={id="root"}, transitions=refs[:]}}
	m: Merged
	err := merge_layers(layers,100,&m)
	testing.expect_value(t,err.code,.Count_Limit)
	testing.expect_value(t,err.at,Origin{0,256,1256,.Transitions})
	testing.expect_value(t,m.edge_count,0)
	layers[0].transitions = refs[:256]
	err = merge_layers(layers,100,&m)
	testing.expect_value(t,err.code,.Missing_Field)
	testing.expect_value(t,m.edge_count,0)
}
