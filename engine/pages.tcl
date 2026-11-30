# pages.tcl  -- OrCAD Capture 22.1
# Page numbering tools: insert a page at a page number, or renumber all pages. Each keeps four things in step on every page:
#   * the number prefix of the page name      (067_M.2_E-KEY... -> 068_M.2_E-KEY...)
#   * the title block's Page Number
#   * the title block's Page Count
#   * the intersheet references (IREF) on off-page connectors and ports
#
#   ::orcadai::pages_report                 read-only JSON of all of the above
#   ::orcadai::insert_page NUMBER NAME
#   ::orcadai::renumber_pages               after pages were deleted or added by hand
#
# Pages are never deleted from here: removing a page through the database
# while Capture has it open crashes Capture. Delete the page in Capture
# (project manager, Delete), then run renumber_pages to close the gap.
#
# Nothing is saved. Requires read_page.tcl, connect.tcl, template.tcl, design.tcl.

namespace eval ::orcadai {}

proc ::orcadai::jnum {v} { return [expr {[string is integer -strict $v] ? $v : "null"}] }

# ------------------------------------------------------------------ reading

proc ::orcadai::pg_design {} {
    if {[catch {set design [GetActivePMDesign]}] || $design eq "" || $design eq "NULL"} { error "no design is open in Capture" }
    return [list $design [cstr $design GetName]]
}

proc ::orcadai::pg_guard {path} {
    variable write_allow
    if {![::orcadai::write_ok $path]} {
        error "WRITE BLOCKED: active design '$path' does not match allow pattern '[join $write_allow { | }]'"
    }
    ::orcadai::expect_check $path
}

proc ::orcadai::pg_tbs {pg st} {
    set l {}
    set it [$pg NewTitleBlocksIter $st]
    set tb [$it NextTitleBlock $st]
    while {$tb != "NULL"} { lappend l $tb; set tb [$it NextTitleBlock $st] }
    catch {delete_DboPageTitleBlocksIter $it}
    return $l
}

# Off-page connectors and ports of a page: {object kind name IREF}
proc ::orcadai::pg_irefs {pg st} {
    set out {}
    catch {
        set it [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]
        set o [$it NextOffPageConnector $st]
        while {$o != "NULL"} {
            lappend out [list $o offpage [cstr $o GetName] [prop $o IREF]]
            set o [$it NextOffPageConnector $st]
        }
        catch {delete_DboPageOffPageConnectorsIter $it}
    }
    catch {
        set it [$pg NewPortsIter $st]
        set o [$it NextPort $st]
        while {$o != "NULL"} {
            lappend out [list $o port [cstr $o GetName] [prop $o IREF]]
            set o [$it NextPort $st]
        }
        catch {delete_DboPagePortsIter $it}
    }
    return $out
}

# Every page of the active design as a dict:
#   sch schname pg name tbs num cnt digits rest
# num / cnt = the first title block's Page Number / Page Count ("" without one)
# digits / rest = the page name split into its number prefix and the rest
proc ::orcadai::pg_scan {} {
    lassign [pg_design] design path
    set st [DboState]
    set pages {}
    set schs {}
    set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set schname [cstr $sch GetName]
        lappend schs $schname
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set name [cstr $pg GetName]
            set tbs [pg_tbs $pg $st]
            set num ""; set cnt ""
            if {[llength $tbs]} {
                # what the title block shows; the stored numbers as fallback
                set num [prop [lindex $tbs 0] "Page Number"]
                set cnt [prop [lindex $tbs 0] "Page Count"]
                if {$num eq ""} { catch {set num [[lindex $tbs 0] GetPageNumber $st]} }
                if {$cnt eq ""} { catch {set cnt [[lindex $tbs 0] GetPageCount $st]} }
            }
            set digits ""; set rest $name
            regexp {^(\d+)(.*)$} $name -> digits rest
            lappend pages [dict create sch $sch schname $schname pg $pg name $name tbs $tbs num $num cnt $cnt digits $digits rest $rest]
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    return [list $design $path $schs $pages]
}

proc ::orcadai::pg_size {pg} {
    set s ""
    catch {set s "[cstr $pg GetSizeName] [$pg GetPageWidth]x[$pg GetPageHeight]"}
    return $s
}

# the page's number in Capture's page directory of its schematic
proc ::orcadai::sch_pagenum {e} {
    set n ""
    catch {set n [[dict get $e sch] GetPageNumber [DboTclHelper_sMakeCString [dict get $e name]] [DboState]]}
    return $n
}

proc ::orcadai::pages_report {} {
    lassign [pg_scan] design path schs pages
    set st [DboState]
    set items {}
    foreach p $pages {
        set pg [dict get $p pg]
        set irefs {}
        foreach r [pg_irefs $pg $st] {
            lassign $r o kind nm iref
            lappend irefs "\[[jstr $kind],[jstr $nm],[jstr $iref]\]"
        }
        set pn [sch_pagenum $p]
        set tb ""
        if {[llength [dict get $p tbs]]} { set tb [cstr [lindex [dict get $p tbs] 0] GetName] }
        lappend items "{\"name\":[jstr [dict get $p name]],\"number\":[jnum [dict get $p num]],\"count\":[jnum [dict get $p cnt]],\"page_number\":[jnum $pn],\"tbs\":[llength [dict get $p tbs]],\"tb\":[jstr $tb],\"size\":[jstr [pg_size $pg]],\"irefs\":[jlist $irefs]}"
    }
    return "{\"design\":[jstr $path],\"schematics\":[llength $schs],\"pages\":[jlist $items]}"
}

# ------------------------------------------------------------------ helpers

# Width of the number prefix: what the pages use now (at least 3), one more
# when the new page count no longer fits.
proc ::orcadai::pg_width {pages total} {
    set w 3
    foreach p $pages { set w [expr {max($w, [string length [dict get $p digits]])}] }
    return [expr {max($w, [string length $total])}]
}

proc ::orcadai::pg_name {width number rest} { return [format "%0${width}d%s" $number $rest] }

# The numbering must be clean before a page is inserted or deleted: every
# page has a title block and the numbers are exactly 1..N.
proc ::orcadai::pg_require_clean {pages} {
    set n [llength $pages]
    set seen [dict create]
    foreach p $pages {
        set num [dict get $p num]
        if {$num eq ""} { error "page '[dict get $p name]' has no title block page number; run renumber_pages first" }
        if {$num < 1 || $num > $n || [dict exists $seen $num]} {
            error "the page numbers are not 1 to $n without gaps or duplicates (page '[dict get $p name]' has $num); run check_page_numbers, then renumber_pages"
        }
        dict set seen $num 1
        if {[dict get $p digits] ne "" && [scan [dict get $p digits] %d] != $num} {
            error "page '[dict get $p name]' has title block page number $num; run check_page_numbers, then renumber_pages"
        }
    }
}

# New IREF text after renumbering: {text known}. Only the plain form written
# by Capture (numbers separated by commas) is rewritten; anything else is
# left alone and reported.
proc ::orcadai::pg_iref_map {val map} {
    set out {}
    foreach p [split $val ,] {
        set t [string trim $p]
        if {![regexp {^\d+$} $t]} { return [list $val 0] }
        scan $t %d n
        if {[dict exists $map $n]} { set n [dict get $map $n] }
        if {$n ne "" && [lsearch -exact $out $n] < 0} { lappend out $n }
    }
    return [list [join $out ,] 1]
}

proc ::orcadai::pg_find {sch name st} {
    set found ""
    set pit [$sch NewPagesIter $st]
    set pg [$pit NextPage $st]
    while {$pg != "NULL"} {
        if {[cstr $pg GetName] eq $name} { set found $pg }
        set pg [$pit NextPage $st]
    }
    catch {delete_DboSchematicPagesIter $pit}
    return $found
}

proc ::orcadai::pg_rename {sch pg newname} {
    set old [cstr $pg GetName]
    if {[catch {$sch Rename $pg [DboTclHelper_sMakeCString $newname]} e]} { error "Capture refused to rename page '$old' to '$newname': $e" }
    if {[cstr $pg GetName] ne $newname} { error "page '$old' was not renamed to '$newname' (it is now '[cstr $pg GetName]')" }
}

# ------------------------------------------------------------------- apply

# entries: dicts with  sch pg name tbs old new newname   (old = "" for a new page)
# total:   page count written into every title block
# dropped: page numbers that no longer exist (removed from the IREFs)
# Returns a dict of counts and notes.
proc ::orcadai::pg_apply {design entries total dropped} {
    set st [DboState]
    set notes {}

    # 1. intersheet references: old page number -> new page number
    set map [dict create]
    set amb {}
    foreach e $entries {
        set old [dict get $e old]
        if {$old eq ""} continue
        if {[dict exists $map $old] && [dict get $map $old] ne [dict get $e new]} { lappend amb $old }
        dict set map $old [dict get $e new]
    }
    foreach d $dropped { dict set map $d "" }
    foreach a [lsort -unique $amb] {
        dict unset map $a
        lappend notes "page number $a was used by more than one page: references to it were left unchanged"
    }
    set identity 1
    dict for {k v} $map { if {$k ne $v} { set identity 0 } }
    set irefs 0; set unknown 0; set failed 0
    if {!$identity} {
        foreach e $entries {
            set pg [dict get $e pg]
            set touched 0
            foreach r [pg_irefs $pg $st] {
                lassign $r o kind nm iref
                if {$iref eq ""} continue
                lassign [pg_iref_map $iref $map] newv known
                if {!$known} {
                    incr unknown
                    if {$unknown <= 5} { lappend notes "reference '$iref' of $nm on [dict get $e name] is not a plain list of page numbers: left unchanged" }
                    continue
                }
                if {$newv eq $iref} continue
                catch {set_prop $o IREF $newv}
                if {[prop $o IREF] ne $newv} {
                    incr failed
                    if {$failed <= 5} { lappend notes "could not change the reference of $nm on [dict get $e name] from '$iref' to '$newv'" }
                } else {
                    incr irefs
                    set touched 1
                }
            }
            if {$touched} { catch {$pg MarkModified} }
        }
    }

    # 2. title blocks: page number and page count
    set tbn 0; set tbc 0
    foreach e $entries {
        set new [dict get $e new]
        foreach tb [dict get $e tbs] {
            set ch 0
            if {[catch {$tb GetPageNumber $st} v] || $v != $new} { $tb SetPageNumber $new; incr tbn; set ch 1 }
            if {[catch {$tb GetPageCount $st} v] || $v != $total} { $tb SetPageCount $total; incr tbc; set ch 1 }
            # the properties the title block shows (and Capture checks): the
            # setters above do not always reach them
            if {[prop $tb "Page Number"] ne $new} { catch {set_prop $tb "Page Number" $new}; if {!$ch} { incr tbn }; set ch 1 }
            if {[prop $tb "Page Count"] ne $total} { catch {set_prop $tb "Page Count" $total}; incr tbc; set ch 1 }
            if {$ch} { catch {$tb MarkModified} }
        }
        catch {[dict get $e pg] MarkModified}
    }
    # Capture's own page directory (ORCAP-11010 "More than one page is
    # numbered N"). A number still held by another page is not taken, so set
    # them in rounds until every page has its own.
    foreach round {1 2 3 4} {
        set left 0
        foreach e $entries {
            set new [dict get $e new]
            if {[sch_pagenum $e] == $new} continue
            catch {[dict get $e sch] SetPageNumber [dict get $e pg] $new}
            if {[sch_pagenum $e] != $new} { incr left }
        }
        if {!$left} break
    }

    # 3. page names. A page is renamed only once its new name is free, so two
    #    pages never carry the same name; a closed cycle is opened with a
    #    temporary name.
    set used [dict create]
    foreach e $entries { dict set used [dict get $e name] 1 }
    set pending {}
    foreach e $entries { if {[dict get $e name] ne [dict get $e newname]} { lappend pending $e } }
    set renamed 0
    set tmpn 0
    while {[llength $pending]} {
        set rest {}
        set progress 0
        foreach e $pending {
            set new [dict get $e newname]
            if {[dict exists $used $new]} { lappend rest $e; continue }
            pg_rename [dict get $e sch] [dict get $e pg] $new
            dict unset used [dict get $e name]
            dict set used $new 1
            incr renamed
            set progress 1
        }
        set pending $rest
        if {!$progress && [llength $pending]} {
            set e [lindex $pending 0]
            set tmp "~renumber[incr tmpn]"
            pg_rename [dict get $e sch] [dict get $e pg] $tmp
            dict unset used [dict get $e name]
            dict set used $tmp 1
            dict set e name $tmp
            lset pending 0 $e
        }
    }

    foreach e $entries { catch {[dict get $e sch] MarkModified} }
    catch {DboSession_MarkAllLibForSave $::DboSession_s_pDboSession $design}
    catch {capRefreshTabs}
    catch {UpdateActiveSchematicFrame}
    return [dict create renamed $renamed tb_numbers $tbn tb_counts $tbc irefs $irefs iref_unknown $unknown iref_failed $failed notes $notes]
}

proc ::orcadai::pg_result {kind stats mapping extra} {
    set m {}
    foreach {a b} $mapping { lappend m "\[[jstr $a],[expr {$b eq "\x00" ? "null" : [jstr $b]}]\]" }
    set n {}
    foreach x [dict get $stats notes] { lappend n [jstr $x] }
    set j "{\"op\":[jstr $kind]"
    foreach k {renamed tb_numbers tb_counts irefs iref_unknown iref_failed} { append j ",\"$k\":[dict get $stats $k]" }
    dict for {k v} $extra { append j ",\"$k\":[expr {[string is integer -strict $v] ? $v : [jstr $v]}]" }
    append j ",\"notes\":[jlist $n],\"mapping\":[jlist $m]}"
    return $j
}

# ------------------------------------------------------------------ new page

# The page whose setup a new page copies: one from the largest group of pages
# sharing page size and title block, the nearest one before the new number.
proc ::orcadai::pg_template {pages number} {
    set groups [dict create]
    foreach p $pages {
        if {![llength [dict get $p tbs]]} continue
        set k "[pg_size [dict get $p pg]]|[cstr [lindex [dict get $p tbs] 0] GetName]"
        dict lappend groups $k $p
    }
    set best {}
    dict for {k l} $groups { if {[llength $l] > [llength $best]} { set best $l } }
    if {![llength $best]} { error "no page with a title block to copy the page setup from" }
    set tpl [lindex $best 0]
    set bd 1e9
    foreach p $best {
        set d [expr {abs([dict get $p num] - ($number - 1))}]
        if {$d < $bd} { set bd $d; set tpl $p }
    }
    return $tpl
}

# Page-level settings (size, borders, grid references) copied from $tpl.
proc ::orcadai::pg_copy_setup {new tpl notesVar} {
    upvar $notesVar notes
    if {[catch {
        $new SetPageSizeInfo [$tpl GetPageWidth] [$tpl GetPageHeight] [$tpl GetPinToPin] [$tpl GetIsMetric]
    } e]} { lappend notes "page size not copied: $e" }
    catch {$new SetSizeName [DboTclHelper_sMakeCString [cstr $tpl GetSizeName]]}
    foreach g {BorderDisplayed BorderPrinted GridRefDisplayed GridRefPrinted TitleBlockDisplayed TitleBlockPrinted ANSIGridRefs} {
        catch {$new Set$g [$tpl Get$g]}
    }
    if {[pg_size $new] ne [pg_size $tpl]} { lappend notes "page size is [pg_size $new], the other pages use [pg_size $tpl]" }
}

# Effective properties of an object as a dict.
proc ::orcadai::pg_props {obj} {
    set d [dict create]
    catch {
        set it [$obj NewEffectivePropsIter [DboState]]
        set n [DboTclHelper_sMakeCString]
        set v [DboTclHelper_sMakeCString]
        set t [DboTclHelper_sMakeDboValueType]
        set e [DboTclHelper_sMakeInt]
        set s [$it NextEffectiveProp $n $v $t $e]
        while {[$s OK] == 1} {
            dict set d [DboTclHelper_sGetConstCharPtr $n] [DboTclHelper_sGetConstCharPtr $v]
            set s [$it NextEffectiveProp $n $v $t $e]
        }
    }
    return $d
}

# Create page $newname in schematic $schname like page dict $tpl: same page
# size and the same title block at the same place with the same texts.
# Returns the new page object.
proc ::orcadai::pg_create {sch schname newname tpl notesVar} {
    upvar $notesVar notes
    set st [DboState]
    if {[catch {NPage $schname $newname} e]} {
        lappend notes "NPage failed ($e); page made through the database"
        $sch NewPage $st [DboTclHelper_sMakeCString $newname]
    }
    set pg [pg_find $sch $newname $st]
    if {$pg eq ""} { error "the new page '$newname' was not created" }
    set tpg [dict get $tpl pg]
    pg_copy_setup $pg $tpg notes

    set ttb [lindex [dict get $tpl tbs] 0]
    set want [cstr $ttb GetName]
    set tloc [pt $ttb GetLocation $st]
    set have [pg_tbs $pg $st]
    set same 0
    if {[llength $have] == 1 && [cstr [lindex $have 0] GetName] eq $want && [pt [lindex $have 0] GetLocation $st] eq $tloc} { set same 1 }
    if {!$same} {
        # replace whatever title block the new page came with by a copy of the
        # template page's
        if {[catch {
            OPage $schname $newname
            foreach tb $have { UnSelectAll; SelectObjectById [$tb GetId $st]; Delete }
            OPage $schname [dict get $tpl name]
            UnSelectAll
            SelectObjectById [$ttb GetId $st]
            Copy
            UnSelectAll
            OPage $schname $newname
            set ap [GetActivePage]
            Paste [uu $ap [lindex $tloc 0]] [uu $ap [lindex $tloc 1]]
            UnSelectAll
        } e]} { lappend notes "title block not copied: $e" }
        set pg [pg_find $sch $newname $st]
        set have [pg_tbs $pg $st]
    }
    if {[llength $have] != 1} {
        lappend notes "the new page has [llength $have] title blocks (expected 1)"
    } else {
        set tb [lindex $have 0]
        if {[cstr $tb GetName] ne $want} { lappend notes "title block is [cstr $tb GetName], the other pages use $want" }
        set loc [pt $tb GetLocation $st]
        if {$loc ne $tloc} {
            catch {$tb Move [DboTclHelper_sMakeCPoint [expr {[lindex $tloc 0] - [lindex $loc 0]}] [expr {[lindex $tloc 1] - [lindex $loc 1]}]]}
            set loc [pt $tb GetLocation $st]
            if {$loc ne $tloc} { lappend notes "title block is at $loc, on the other pages at $tloc" }
        }
        # texts typed into the title block (revision, document number ...)
        set tp [pg_props $ttb]
        set np [pg_props $tb]
        dict for {k v} $tp {
            if {[regexp {^(Page |Design |Schematic |Source |Location |Name$|Color$|ID$)} $k]} continue
            if {![dict exists $np $k] || [dict get $np $k] ne $v} {
                catch {set_prop $tb $k $v}
                if {[prop $tb $k] ne $v} { lappend notes "title block text '$k' not copied" }
            }
        }
    }
    return $pg
}

# Name of a new page after its number prefix: a prefix typed by the user is
# dropped, and names that do not start with - or _ get an underscore.
proc ::orcadai::pg_rest {name} {
    set name [string trim $name]
    regexp {^\d{2,4}([_-].*)$} $name -> name
    if {$name eq ""} { error "give the new page a name" }
    if {![regexp {^[-_]} $name]} { set name "_$name" }
    return $name
}

# ------------------------------------------------------------------ commands

proc ::orcadai::insert_page {number name} {
    lassign [pg_scan] design path schs pages
    pg_guard $path
    if {[llength $schs] != 1} { error "the design has [llength $schs] schematic folders; page numbering tools handle designs with one" }
    set n [llength $pages]
    pg_require_clean $pages
    if {![string is integer -strict $number] || $number < 1 || $number > $n + 1} {
        error "the page number must be 1 to [expr {$n + 1}] (the design has $n pages)"
    }
    set total [expr {$n + 1}]
    set width [pg_width $pages $total]
    set newname [pg_name $width $number [pg_rest $name]]
    if {[string length $newname] > 31} { error "page name '$newname' is [string length $newname] characters long; Capture allows 31" }
    foreach p $pages {
        if {[string equal -nocase [dict get $p name] $newname]} { error "a page named '$newname' already exists" }
    }
    set tpl [pg_template $pages $number]
    set sch [dict get [lindex $pages 0] sch]
    set schname [dict get [lindex $pages 0] schname]
    set notes {}
    set st [DboState]

    # the new page first: if Capture refuses it, nothing else has changed
    set pg [pg_create $sch $schname $newname $tpl notes]

    set entries {}
    set mapping {}
    foreach p $pages {
        set old [dict get $p num]
        set new [expr {$old >= $number ? $old + 1 : $old}]
        set nn [dict get $p name]
        if {[dict get $p digits] ne ""} { set nn [pg_name $width $new [dict get $p rest]] }
        if {[string length $nn] > 31} { error "page '[dict get $p name]' would become '$nn', longer than the 31 characters Capture allows" }
        lappend entries [dict create sch [dict get $p sch] pg [dict get $p pg] name [dict get $p name] tbs [dict get $p tbs] old $old new $new newname $nn]
        lappend mapping [dict get $p name] $nn
    }
    lappend entries [dict create sch $sch pg $pg name $newname tbs [pg_tbs $pg $st] old "" new $number newname $newname]
    set stats [pg_apply $design $entries $total {}]
    dict set stats notes [concat $notes [dict get $stats notes]]
    catch {OPage $schname $newname}
    return [pg_result insert $stats $mapping [dict create created $newname number $number total $total like [dict get $tpl name]]]
}

# Number all pages 1..N in the order of their names (number prefix first) and
# bring name prefixes, title blocks and references in line.
proc ::orcadai::renumber_pages {} {
    lassign [pg_scan] design path schs pages
    pg_guard $path
    if {[llength $schs] != 1} { error "the design has [llength $schs] schematic folders; page numbering tools handle designs with one" }
    set keyed {}
    foreach p $pages {
        set d [dict get $p digits]
        lappend keyed [list [expr {$d eq "" ? 1 : 0}] [expr {$d eq "" ? 0 : [scan $d %d]}] [dict get $p name] $p]
    }
    set keyed [lsort -dictionary -index 2 $keyed]
    set keyed [lsort -integer -index 1 $keyed]
    set keyed [lsort -integer -index 0 $keyed]
    set total [llength $pages]
    set width [pg_width $pages $total]
    set entries {}
    set mapping {}
    set i 0
    foreach k $keyed {
        set p [lindex $k 3]
        incr i
        set nn [dict get $p name]
        if {[dict get $p digits] ne ""} { set nn [pg_name $width $i [dict get $p rest]] }
        if {[string length $nn] > 31} { error "page '[dict get $p name]' would become '$nn', longer than the 31 characters Capture allows" }
        lappend entries [dict create sch [dict get $p sch] pg [dict get $p pg] name [dict get $p name] tbs [dict get $p tbs] old [dict get $p num] new $i newname $nn]
        lappend mapping [dict get $p name] $nn
    }
    # page numbers that no page carries any more (a page deleted in Capture):
    # references to them are removed
    set have [dict create]
    set top $total
    foreach p $pages {
        if {[dict get $p num] ne ""} { dict set have [dict get $p num] 1; set top [expr {max($top, [dict get $p num])}] }
        if {[dict get $p cnt] ne ""} { set top [expr {max($top, [dict get $p cnt])}] }
    }
    set dropped {}
    for {set k 1} {$k <= $top} {incr k} { if {![dict exists $have $k]} { lappend dropped $k } }
    set stats [pg_apply $design $entries $total $dropped]
    return [pg_result renumber $stats $mapping [dict create total $total gone [join $dropped ,]]]
}
