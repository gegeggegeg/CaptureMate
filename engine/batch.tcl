# batch.tcl  -- OrCAD Capture 22.1
# Transaction support for apply_batch (orcad_mcp_server.js): before the first
# edit on a page the ids of every part, wire and symbol on it are recorded;
# batch_rollback deletes everything that was added on those pages since.
# Objects deleted inside the batch (remove_part) cannot be brought back this
# way; the MCP server reports them.
#
# Requires template.tcl (all_ids, rollback) and connect.tcl (guard).

namespace eval ::orcadai::batch {
    variable marks
    if {![info exists marks]} { set marks {} }
}

proc ::orcadai::batch_begin {} {
    set ::orcadai::batch::marks [dict create]
    return "batch started"
}

# Record the page's object ids once per batch. The page must be active.
proc ::orcadai::batch_mark {page} {
    guard $page
    set name [cstr $page GetName]
    if {![dict exists $::orcadai::batch::marks $name]} {
        dict set ::orcadai::batch::marks $name [all_ids $page [DboState]]
    }
    return $name
}

# Delete what the batch added, page by page. Returns {page n ...}.
proc ::orcadai::batch_rollback {opener} {
    set out {}
    dict for {name before} $::orcadai::batch::marks {
        set p [{*}$opener $name]
        guard $p
        lappend out $name [rollback $p [DboState] $before]
    }
    set ::orcadai::batch::marks [dict create]
    return $out
}

proc ::orcadai::batch_end {} {
    set n [dict size $::orcadai::batch::marks]
    set ::orcadai::batch::marks [dict create]
    return "batch closed ($n page(s) touched)"
}
