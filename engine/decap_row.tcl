# decap_row.tcl  -- OrCAD Capture 22.1
# A row of decoupling capacitors on one power pin, drawn the way engineers
# draw them: capacitors side by side, every top pin on one horizontal power
# rail, every bottom pin on one ground rail, a single power symbol (or net
# name) and a single ground symbol at the end of the rails next to the IC.
#
#   ::orcadai::add_decap_row REF PIN GROUND {{lib sym value props} ...}
#
# All-or-nothing: on any error everything drawn is removed again.
# Requires template.tcl (probe_geom, find_spot, occupancy, place_part ...),
# connect.tcl and route.tcl (label_net).

namespace eval ::orcadai {}

# Power/ground symbol whose connection point lands exactly on (x,y): placed
# once, measured, and placed again shifted if Capture put it elsewhere.
# Returns the symbol id.
proc ::orcadai::place_symbol_exact {page st kind lib symbol name x y} {
    set before {}
    foreach s [symbols $page $st] { lappend before [lindex $s 2] }
    place_power_symbol $page $st $kind $lib $symbol $name $x $y
    set new [new_symbol $page $st $before]
    lassign [lindex $new 4] sx sy
    if {$sx != $x || $sy != $y} {
        set ox [expr {$sx - $x}]; set oy [expr {$sy - $y}]
        UnSelectAll; SelectObjectById [lindex $new 2]; Delete; UnSelectAll
        place_power_symbol $page $st $kind $lib $symbol $name [expr {$x - $ox}] [expr {$y - $oy}]
        set new [new_symbol $page $st $before]
        lassign [lindex $new 4] sx sy
        if {$sx != $x || $sy != $y} { error "$kind symbol '$name' lands at ($sx,$sy), expected ($x,$y)" }
    }
    return [lindex $new 2]
}

proc ::orcadai::snap10 {v} { return [expr {int(round($v / 10.0)) * 10}] }
proc ::orcadai::floor10 {v} { return [expr {int(floor($v / 10.0)) * 10}] }
proc ::orcadai::ceil10 {v} { return [expr {int(ceil($v / 10.0)) * 10}] }

# Box of a displayed property text, relative to the part's location.
proc ::orcadai::dp_box {dp} {
    set r [$dp GetBoundingBox]
    set tl [DboTclHelper_sGetCRectTopLeft $r]
    set br [DboTclHelper_sGetCRectBottomRight $r]
    return [list [DboTclHelper_sGetCPointX $tl] [DboTclHelper_sGetCPointY $tl] [DboTclHelper_sGetCPointX $br] [DboTclHelper_sGetCPointY $br]]
}

# Turn every displayed text of a part (reference, value, characteristic ...)
# to read vertically and stack them in one column just right of the body,
# centred on the body's height. Returns the column box in page coordinates.
proc ::orcadai::stack_texts_right {inst st} {
    lassign [pt $inst GetLocation $st] lx ly
    lassign [bbox_of $inst $st] bx1 by1 bx2 by2
    set dps {}
    set dit [$inst NewDisplayPropsIter $st]
    set dp [$dit NextProp $st]
    while {$dp != "NULL"} {
        lappend dps [list [cstr $dp GetName] $dp]
        set dp [$dit NextProp $st]
    }
    catch {delete_DboDisplayPropsIter $dit}
    if {![llength $dps]} { return [list $bx2 $by1 $bx2 $by2] }
    # reference first, then value, then the rest in their own order
    set order {}
    foreach want {{Part Reference} Value} {
        foreach d $dps { if {[lindex $d 0] eq $want} { lappend order $d } }
    }
    foreach d $dps { if {[lindex $d 0] ni {{Part Reference} Value}} { lappend order $d } }
    # Capture does not refresh a text's box after it is changed or turned, so
    # the size comes from the string itself (measured: about 5 units per
    # character, 12 units across once turned).
    set items {}
    set total 0
    foreach d $order {
        set dp [lindex $d 1]
        set txt [prop $inst [lindex $d 0]]
        if {[lindex $d 0] eq "Part Reference"} { set txt [cstr $inst GetReference] }
        set len [expr {5 * [string length $txt] + 4}]
        # left-justified, so the location is where the text starts (some
        # texts, such as Characteristic, are right-justified by default)
        catch {$dp SetHorizontalTextJustification 0}
        $dp SetRotation 1
        if {[$dp GetRotation $st] != 1} { error "text '[lindex $d 0]' of [cstr $inst GetReference] did not turn vertical" }
        # where the location sits along the text: 0 left = its start (the
        # lower end once turned), 1 centre = its middle, 2 right = its end
        set j 0
        catch {set j [$dp GetHorizontalTextJustification]}
        lappend items [list $dp $len $j]
        set total [expr {$total + $len}]
    }
    set gap 4
    set width 12
    set total [expr {$total + $gap * ([llength $items] - 1)}]
    # column relative to the part location: just right of the body, centred
    # on the body's height
    set cx [expr {$bx2 - $lx + 3}]
    set cy [expr {int(round(($by1 + $by2) / 2.0 - $ly - $total / 2.0))}]
    set top $cy
    foreach it $items {
        lassign $it dp len j
        # put the text in its slot cy .. cy+len (it reads upwards)
        # measured in Capture: a left-justified text turned this way has its
        # location at its upper end and runs downwards
        switch -- $j {
            0       { set ly2 $cy }
            1       { set ly2 [expr {$cy + $len / 2}] }
            default { set ly2 [expr {$cy + $len}] }
        }
        $dp SetLocation [DboTclHelper_sMakeCPoint $cx $ly2]
        catch {$dp SetBoundingBoxDirty 1}
        set cy [expr {$cy + $len + $gap}]
    }
    catch {$inst MarkModified}
    return [list [expr {$lx + $cx}] [expr {$ly + $top}] [expr {$lx + $cx + $width}] [expr {$ly + $top + $total}]]
}

proc ::orcadai::add_decap_row {ref pin gname caps {radius 400}} {
    variable geom
    set st [DboState]
    set page [GetActivePage]
    guard $page
    if {[llength $caps] < 1} { error "no capacitors given" }
    set before [all_ids $page $st]
    if {[catch {
        set net [target_net_name $ref $pin ""]
        lassign [find_pin $page $ref $pin $st] tinst tpin
        lassign [pin_geom $tpin $st] tx ty tdx tdy
        set use_symbol [has_power_symbol $net]
        if {![has_power_symbol $gname]} { error "no '$gname' ground symbol on this page to copy" }

        set obs [obstacles $page $st]
        lassign [page_size $page] W H
        if {$W > 1e8 || $H > 1e8} { set W 4400; set H 3400 }

        # shape of every capacitor type (vertical: pin 1 up, pin 2 down)
        set shapes {}
        foreach c $caps {
            lassign $c lib sym
            set key "$lib|$sym"
            if {[info exists geom($key)] && [llength $geom($key)] < 4} { unset geom($key) }
            if {![info exists geom($key)]} {
                lassign [find_spot $obs [list [list -40 -120 120 180]] $tx $ty $tdx $tdy [expr {$radius * 2}] $W $H] px py
                set geom($key) [probe_geom $page $st $lib $sym $px $py]
            }
            lappend shapes $geom($key)
        }

        # footprint of the whole row, relative to the first capacitor's
        # placement point, drawn the way the design's engineers draw a row:
        # capacitors 0.6 in apart (wider only when a text needs it), texts
        # horizontal right of each body, the power rail 0.1 in above the top
        # pins and the ground bus 0.2 in below the bottom pins, one power
        # symbol above the left end and one ground symbol below the right end
        ::orcadai::style::learn $page
        set pitch0 [::orcadai::style::get decap_pitch]
        set rg $::orcadai::style::P(decap_rail_gap)
        set gg $::orcadai::style::P(decap_gnd_gap)
        set ps [::orcadai::style::stub power]
        set gs [::orcadai::style::stub ground]
        set x 0
        set xs {}
        set tops {}; set bots {}
        set lastw 0
        foreach c $caps sh $shapes {
            lassign $c lib sym value props
            set chars [expr {max(7, [string length $value])}]
            foreach {pn pv} $props { if {$pn eq "Characteristic"} { set chars [expr {max($chars, [string length $pv])}] } }
            set tw [expr {6 * $chars + 24}]
            lassign $sh nrot rel_bbox rel_pins rel_full
            foreach p $rel_pins {
                lassign $p num hx hy dx dy
                if {$dy < 0} { lappend tops [list [expr {$x + $hx}] $hy] } else { lappend bots [list [expr {$x + $hx}] $hy] }
            }
            lappend xs $x
            set x [expr {$x + max($pitch0, [ceil10 [expr {$tw + 10}]])}]
            set lastw $tw
        }
        set ytop 1e9; set ybot -1e9
        foreach t $tops { set ytop [expr {min($ytop, [lindex $t 1] - $rg)}] }
        foreach b $bots { set ybot [expr {max($ybot, [lindex $b 1] + $gg)}] }
        set xa [lindex $tops 0 0]
        set xz [lindex $bots end 0]
        set boxes {}
        lappend boxes [list [expr {$xa - 15}] [expr {$ytop - 4}] [expr {$xz + $lastw}] [expr {$ybot + 4}]]
        set tw [expr {6 * [string length $net] + 20}]
        if {$use_symbol} {
            lappend boxes [list [expr {$xa - $tw}] [expr {$ytop - $ps - 40}] [expr {$xa + $tw}] $ytop]
        } else {
            set al [alias_len $net]
            lappend boxes [list [expr {$xa - $al - 10}] [expr {$ytop - 16}] $xa [expr {$ytop + 2}]]
        }
        set gw [expr {6 * [string length $gname] + 20}]
        lappend boxes [list [expr {$xz - $gw}] $ybot [expr {$xz + $gw}] [expr {$ybot + $gs + 40}]]

        lassign [find_spot $obs $boxes $tx $ty $tdx $tdy $radius $W $H] gx gy

        set placed {}
        set i 0
        foreach c $caps sh $shapes {
            lassign $c lib sym value props
            lassign $sh nrot rel_bbox rel_pins rel_full
            set px [snap10 [expr {$gx + [lindex $xs $i]}]]
            set id [place_part $page $st $lib $sym $px $gy $nrot]
            set inst [inst_by_id $page $st $id]
            set oldref [cstr $inst GetReference]
            if {[regexp {^([A-Za-z_]+)\?$} $oldref -> pfx]} {
                set_prop $inst "Part Reference" [next_reference $page $pfx]
            }
            set inst [inst_by_id $page $st $id]
            if {$value ne ""} { set_prop $inst "Value" $value }
            foreach {pn pv} $props { set_prop [inst_by_id $page $st $id] $pn $pv }
            set_prop [inst_by_id $page $st $id] ORCADAI_PLACED 1
            set inst [inst_by_id $page $st $id]
            catch {::orcadai::style::apply_texts $page $inst}
            set inst [inst_by_id $page $st $id]
            set m [measure_inst $inst $st]
            lassign [lindex $m 0] lx ly
            set top ""; set bot ""
            foreach p [lindex $m 2] {
                lassign $p num hx hy dx dy
                if {$dy < 0} { set top [list $num $hx $hy] } else { set bot [list $num $hx $hy] }
            }
            if {$top eq "" || $bot eq ""} { error "capacitor $sym is not vertical after placement" }
            lappend placed [list [cstr $inst GetReference] $lx $ly $top $bot $px {}]
            incr i
        }

        # rails: a short vertical stub from every pin, joined end to end
        set ytop 1e9; set ybot -1e9
        foreach p $placed {
            set ytop [expr {min($ytop, [lindex $p 3 2] - $rg)}]
            set ybot [expr {max($ybot, [lindex $p 4 2] + $gg)}]
        }
        set ytop [floor10 $ytop]
        set ybot [ceil10 $ybot]
        foreach p $placed {
            lassign $p r lx ly top bot
            PlaceWire [uu $page [lindex $top 1]] [uu $page [lindex $top 2]] [uu $page [lindex $top 1]] [uu $page $ytop]
            UnSelectAll
            PlaceWire [uu $page [lindex $bot 1]] [uu $page [lindex $bot 2]] [uu $page [lindex $bot 1]] [uu $page $ybot]
            UnSelectAll
        }
        for {set k 1} {$k < [llength $placed]} {incr k} {
            set xp [lindex $placed [expr {$k - 1}] 3 1]
            set xq [lindex $placed $k 3 1]
            PlaceWire [uu $page $xp] [uu $page $ytop] [uu $page $xq] [uu $page $ytop]
            UnSelectAll
            set xp [lindex $placed [expr {$k - 1}] 4 1]
            set xq [lindex $placed $k 4 1]
            PlaceWire [uu $page $xp] [uu $page $ybot] [uu $page $xq] [uu $page $ybot]
            UnSelectAll
        }
        set xa [lindex $placed 0 3 1]
        set xz [lindex $placed end 4 1]
        if {$use_symbol} {
            PlaceWire [uu $page $xa] [uu $page $ytop] [uu $page $xa] [uu $page [expr {$ytop - $ps}]]
            UnSelectAll
            place_symbol_exact $page $st power @copy "" $net $xa [expr {$ytop - $ps}]
            set how "power symbol"
        } else {
            set al [alias_len $net]
            PlaceWire [uu $page [expr {$xa - $al}]] [uu $page $ytop] [uu $page $xa] [uu $page $ytop]
            UnSelectAll
            label_net [list [list [expr {$xa - $al}] $ytop $xa $ytop]] $net
            set how "net name"
        }
        PlaceWire [uu $page $xz] [uu $page $ybot] [uu $page $xz] [uu $page [expr {$ybot + $gs}]]
        UnSelectAll
        place_symbol_exact $page $st ground @copy "" $gname $xz [expr {$ybot + $gs}]

        # every capacitor must now sit between the rail and ground
        set out {}
        foreach p $placed {
            lassign $p r lx ly top bot px
            verify_pin_net $page $st $r [lindex $top 0] $net
            verify_pin_net $page $st $r [lindex $bot 0] $gname
            lappend out "as $r@$lx,$ly"
        }
        # remember the row: remove_part on any of its capacitors removes the
        # whole row with its rails and symbols
        set partids [part_ids $page $st]
        set objs {}
        foreach id [all_ids $page $st] {
            if {[lsearch -exact $before $id] < 0 && [lsearch -exact $partids $id] < 0} { lappend objs $id }
        }
        set rowid "ROW_[lindex $placed 0 0]"
        foreach p $placed {
            set inst [find_part $page [lindex $p 0] $st]
            set_prop $inst ORCADAI_ROW $rowid
            set_prop [find_part $page [lindex $p 0] $st] ORCADAI_ROW_OBJS [join $objs ,]
        }
        set xs {}
        foreach p $placed { lappend xs [lindex $p 5] }
        set result "OK placed row of [llength $placed] on '$net' ($how) and '$gname': [join $out {, }]; row y=$gy x=[join $xs ,]; target $ref.$pin on '$net'"
    } msg]} {
        set n [rollback $page $st $before]
        error "$msg  -- rolled back $n object(s)"
    }
    return $result
}

# Database version: each capacitor given by its Part_Number.
proc ::orcadai::db_add_decap_row {ref pin gname pns} {
    set caps {}
    foreach pn $pns {
        set row [db_part $pn]
        lassign [db_symbol $row] lib sym
        lappend caps [list $lib $sym [dict get $row Value] [db_props_of $row]]
    }
    return [add_decap_row $ref $pin $gname $caps]
}
