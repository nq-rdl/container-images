package helpers

final_stage_start := idx if {
	from_indices := [i | input[i].Cmd == "from"]
	idx := from_indices[count(from_indices) - 1]
}

final_stage_instructions contains instruction if {
	idx := final_stage_start
	instruction := input[j]
	j >= idx
}

# Build steps with ONBUILD triggers unwrapped, as [kind, label, instruction]. kind is the
# lower-case instruction ("run", "env", "arg", "add", ...); label names it in messages
# ("RUN", "ONBUILD RUN"). A trigger runs in every build FROM the image, so the rules that
# read build steps hold it to the same standard. The dockerfile parser drops a trigger's
# flags: an ONBUILD instruction's Flags is always empty.
build_steps contains [lower(instr.Cmd), upper(instr.Cmd), instr] if {
	some instr in input
	instr.Cmd != "onbuild"
}

build_steps contains [lower(instr.SubCmd), concat(" ", ["ONBUILD", upper(instr.SubCmd)]), instr] if {
	some instr in input
	instr.Cmd == "onbuild"
}
