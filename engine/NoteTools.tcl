# NoteTools.tcl -- CaptureMate: write a note (comment text) on a page
# (engine 0.7.10). Loaded after RunTools.tcl; adds these run commands:
#
#   eco.note <where> <text> ?mode?
#       where  a reference on the page (R480): the note goes to the nearest
#              free place to that part; or "x,y": top-left corner in database
#              units (the note is then placed there even if it overlaps, and
#              the overlap is reported)
#       text   lines separated by a newline or by the two characters \n
#       mode   auto (default): one text object, falling back to one object
#              per line when Capture does not keep the line breaks;
#              block: one object only; lines: one object per line
#   eco.note_del <x> <y> <first line>
#       removes the note whose top-left corner is (x,y) and whose text starts
#       with <first line>
#   page.note_ids
#       notes of the active page with their object ids and boxes
#
# The note is placed with Capture's own PlaceText, then read back: its real
# box is checked against everything else on the page and, when the estimate
# was off, it is removed and placed again with the measured size.

namespace eval ::eco {
    # first guess for Capture's default text font, measured on a
    # production design: 5.05 units per character, 9 per line (1 unit = 1/100 in)
    variable note_char_w 5.2
    variable note_line_h 9
}

# Notes on the page as {id x1 y1 x2 y2 text}; id is "" when Capture gives none.
proc ::eco::note_list {page st} {
    set out {}
    set it [$page NewCommentGraphicsIter $st]
    set g [$it NextCommentGraphic $st]
    while {$g != "NULL"} {
        if {[$g GetObjectType] == 61} {
            catch {
                set id ""
                catch {set id [$g GetId $st]}
                if {$id eq ""} { catch {set id [$g GetId]} }
                set ct [[DboGraphicInstanceToDboGraphicCommentTextInst $g] GetDboCommentText]
                set b [$ct GetBoundingBox]
                set tl [DboTclHelper_sGetCRectTopLeft $b]
                set br [DboTclHelper_sGetCRectBottomRight $b]
                set c [DboTclHelper_sMakeCString]
                $ct GetText $c
                lappend out [list $id [DboTclHelper_sGetCPointX $tl] [DboTclHelper_sGetCPointY $tl] \
                    [DboTclHelper_sGetCPointX $br] [DboTclHelper_sGetCPointY $br] [DboTclHelper_sGetConstCharPtr $c]]
            }
        }
        set g [$it NextCommentGraphic $st]
    }
    catch {delete_DboPageCommentGraphicsIter $it}
    return $out
}

# Notes that are on the page now and were not in $before.
proc ::eco::note_new {page st before} {
    set new {}
    foreach n [note_list $page $st] {
        if {[lsearch -exact $before $n] < 0} { lappend new $n }
    }
    return $new
}

# Removes one note record; errors when it is still there afterwards.
proc ::eco::note_drop {page st rec} {
    lassign $rec id x1 y1 x2 y2 txt
    if {$id eq ""} { error "Capture gave no object id for the note at ($x1,$y1); remove it with Undo (Ctrl+Z)" }
    UnSelectAll
    SelectObjectById $id
    Delete
    UnSelectAll
    foreach n [note_list $page $st] {
        if {[lindex $n 0] eq $id} { error "the note at ($x1,$y1) could not be removed; remove it with Undo (Ctrl+Z)" }
    }
    return 1
}

# Places one text object with its top-left corner meant at (x,y); returns its record.
proc ::eco::note_put {page st x y w h text} {
    set before [note_list $page $st]
    UnSelectAll
    PlaceText [::orcadai::uu $page $x] [::orcadai::uu $page $y] \
        [::orcadai::uu $page [expr {$x + $w}]] [::orcadai::uu $page [expr {$y + $h}]] $text
    UnSelectAll
    set new [note_new $page $st $before]
    if {[llength $new] != 1} {
        foreach n $new { catch {note_drop $page $st $n} }
        error "PlaceText made [llength $new] text object(s) instead of one; nothing was kept"
    }
    return [lindex $new 0]
}

proc ::eco::note_size {lines} {
    variable note_char_w
    variable note_line_h
    set maxlen 1
    foreach l $lines { if {[string length $l] > $maxlen} { set maxlen [string length $l] } }
    return [list [expr {int(ceil($note_char_w * $maxlen)) + 6}] [expr {$note_line_h * [llength $lines] + 2}]]
}

# One text object. $boxvar: {ox oy w h} = where the real box sits relative to
# the point given to PlaceText, and its size (updated from the measurement).
# Returns the record, or "LINEBREAKS <text read back>" when the text changed.
proc ::eco::note_block {page st obs W H fixed tx ty text boxvar} {
    upvar $boxvar box
    for {set try 1} {$try <= 2} {incr try} {
        lassign $box ox oy w h
        if {$fixed} {
            set x $tx; set y $ty
        } else {
            lassign [::orcadai::find_spot $obs [list [list $ox $oy [expr {$ox + $w}] [expr {$oy + $h}]]] $tx $ty 0 0 300 $W $H] x y
        }
        set rec [note_put $page $st $x $y $w $h $text]
        lassign $rec id ax1 ay1 ax2 ay2 atext
        if {[string map [list "\r" ""] $atext] ne $text} {
            note_drop $page $st $rec
            return [list LINEBREAKS $atext]
        }
        set box [list [expr {$ax1 - $x}] [expr {$ay1 - $y}] [expr {$ax2 - $ax1}] [expr {$ay2 - $ay1}]]
        set hit [::orcadai::region_hit $obs [expr {$ax1 - 4}] [expr {$ay1 - 4}] [expr {$ax2 + 4}] [expr {$ay2 + 4}]]
        if {$hit eq "" && $W < 1e8 && ($ax1 < 0 || $ay1 < 0 || $ax2 > $W || $ay2 > $H)} { set hit "the page edge" }
        if {$hit eq ""} { return [list OK $rec ""] }
        if {$fixed} { return [list OK $rec $hit] }
        note_drop $page $st $rec
        if {$try == 2} { error "NO SPACE: the note ($w x $h) still touches $hit after measuring its real size; nothing was kept" }
    }
}

proc ::eco::note {where text {mode auto}} {
    lassign [ctx] st page
    if {[lsearch -exact {auto block lines} $mode] < 0} { error "mode must be auto, block or lines" }
    set text [string map [list "\\n" "\n" "\r" ""] $text]
    set text [string trim $text "\n"]
    if {[string trim $text] eq ""} { error "the note is empty" }
    set lines [split $text "\n"]
    lassign [::orcadai::page_size $page] W H
    set obs [::orcadai::obstacles $page $st]
    set fixed [regexp {^(-?\d+),(-?\d+)$} $where -> tx ty]
    if {!$fixed} {
        set inst [::orcadai::find_part $page $where $st]
        lassign [::orcadai::bbox_of $inst $st] bx1 by1 bx2 by2
        set tx [expr {int(($bx1 + $bx2) / 20) * 10}]
        set ty [expr {int(($by1 + $by2) / 20) * 10}]
    }
    lassign [note_size $lines] w h

    if {$mode ne "lines"} {
        set box [list 0 0 $w $h]
        set r [note_block $page $st $obs $W $H $fixed $tx $ty $text box]
        if {[lindex $r 0] eq "OK"} {
            lassign [lindex $r 1] id ax1 ay1 ax2 ay2
            catch {$page MarkModified}
            set warn [expr {[lindex $r 2] eq "" ? "" : "; it touches [lindex $r 2]"}]
            return "OK note placed at ($ax1,$ay1)-($ax2,$ay2), [llength $lines] line(s), one text object (id $id)$warn"
        }
        if {$mode eq "block" || [llength $lines] == 1} {
            error "Capture changed the text; it read back as: [lindex $r 1]"
        }
    }

    # one text object per line, stacked
    set first [list 0 0 [lindex [note_size [list [lindex $lines 0]]] 0] [lindex [note_size [list x]] 1]]
    set done {}
    if {[catch {
        # measure with the first line, then find room for the whole stack
        set r [note_block $page $st $obs $W $H 1 $tx $ty [lindex $lines 0] first]
        if {[lindex $r 0] ne "OK"} { error "Capture changed the text of a single line: [lindex $r 1]" }
        set rec [lindex $r 1]
        lassign $rec id ax1 ay1 ax2 ay2
        set lh [expr {$ay2 - $ay1}]
        set cw [expr {double($ax2 - $ax1) / max(1, [string length [lindex $lines 0]])}]
        note_drop $page $st $rec
        set pitch [expr {int(ceil(($lh + 1) / 10.0)) * 10}]
        set maxlen 1
        foreach l $lines { if {[string length $l] > $maxlen} { set maxlen [string length $l] } }
        set bw [expr {int(ceil($cw * $maxlen)) + 4}]
        set bh [expr {$pitch * ([llength $lines] - 1) + $lh}]
        lassign $first ox oy
        if {$fixed} {
            set x $tx; set y $ty
        } else {
            lassign [::orcadai::find_spot $obs [list [list $ox $oy [expr {$ox + $bw}] [expr {$oy + $bh}]]] $tx $ty 0 0 300 $W $H] x y
        }
        set i 0
        set warn ""
        foreach l $lines {
            if {[string trim $l] ne ""} {
                set lw [expr {int(ceil($cw * [string length $l])) + 4}]
                set rec [note_put $page $st $x [expr {$y + $pitch * $i}] $lw $lh $l]
                lappend done $rec
                lassign $rec id ax1 ay1 ax2 ay2 atext
                if {[string map [list "\r" ""] $atext] ne $l} { error "line [expr {$i + 1}] read back as: $atext" }
                set hit [::orcadai::region_hit $obs [expr {$ax1 - 4}] [expr {$ay1 - 4}] [expr {$ax2 + 4}] [expr {$ay2 + 4}]]
                if {$hit ne ""} {
                    if {!$fixed} { error "NO SPACE: line [expr {$i + 1}] touches $hit" }
                    set warn "; it touches $hit"
                }
            }
            incr i
        }
    } e]} {
        set left 0
        foreach rec $done { if {[catch {note_drop $page $st $rec}]} { incr left } }
        error "$e[expr {$left ? " ($left line(s) could not be removed: use Undo)" : " (nothing was kept)"}]"
    }
    catch {$page MarkModified}
    lassign [lindex $done 0] id ax1 ay1
    lassign [lindex $done end] id2 bx1 by1 bx2 by2
    return "OK note placed from ($ax1,$ay1) to ($bx2,$by2), [llength $done] line(s) as separate text objects$warn"
}

proc ::eco::note_del {x y first} {
    lassign [ctx] st page
    set hits {}
    foreach n [note_list $page $st] {
        lassign $n id x1 y1 x2 y2 txt
        if {$x1 == $x && $y1 == $y && [string first $first $txt] == 0} { lappend hits $n }
    }
    if {[llength $hits] != 1} { error "[llength $hits] note(s) at ($x,$y) start with '$first'; nothing was removed" }
    note_drop $page $st [lindex $hits 0]
    catch {$page MarkModified}
    return "OK note at ($x,$y) removed"
}

namespace eval ::orcadai::run {
    variable cmds
    dict set cmds eco.note      {::eco::note      2 3 edit}
    dict set cmds eco.note_del  {::eco::note_del  3 3 edit}
    dict set cmds page.note_ids {::orcadai::run::note_ids 0 0 read}
}
proc ::orcadai::run::note_ids {} {
    set out {}
    foreach n [::eco::note_list [GetActivePage] [DboState]] {
        lassign $n id x1 y1 x2 y2 txt
        lappend out "id [expr {$id eq {} ? {-} : $id}] ($x1,$y1)-($x2,$y2) [string map [list "\n" { / }] $txt]"
    }
    return [expr {[llength $out] ? [join $out \n] : "no notes on this page"}]
}
