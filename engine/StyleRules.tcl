# StyleRules.tcl -- CaptureMate drawing-style rules (engine 0.7.6)
#
# Drawing habits learned from a set of production schematics (see
# style_profile.tcl to change them). The engine's placing
# commands use them so new parts look like the engineer drew them:
#
#   references   follow the page's own prefix family (L1R12, PC224, SPIR10 ...)
#   part texts   reference / value / characteristic at the offsets the design
#                uses for that symbol and rotation (learned from the open design)
#   stubs        power and ground symbols 0.1 in from the pin (rail up, GND down)
#   series R     drawn horizontally in the signal line
#   decap rows   0.6 in pitch, rail 0.1 in above, GND bus 0.2 in below,
#                one power symbol at the left end, one GND at the right end
#   off-page     OFFPAGELEFT-R on the page that drives the net, -L on pages
#                that receive it, BI-DIRECTIONAL for two-way signals; arrow
#                body away from the wire; stub 0.6 in
#
# Values come from ::orcadai::style::P (house-style defaults, editable in
# style_profile.tcl next to this file) and, for texts and references, from the
# design that is open (learned once per design, ::orcadai::style::forget to
# re-learn).

namespace eval ::orcadai::style {
    variable P
    array set P {
        power_stub      10
        ground_stub     10
        series_horizontal 1
        pull_column     1
        pull_horizontal 1
        alias_horizontal 1
        h_rail_stub     50
        offpage_len     60
        decap_pitch     60
        decap_rail_gap  10
        decap_gnd_gap   20
        min_text_votes  5
        ref_types       {FB TP R C L D Q U Y F J}
    }
    # text offsets used when the open design has too few examples:
    # key "<package>|<rotation>|<mirror>" -> {prop {x y rot} ...}
    variable default_texts {
        10_R_0|0|0 {{Part Reference} {20 -10 0} Value {20 0 0} Characteristic {20 10 0}}
        10_R_0|1|0 {{Part Reference} {-40 0 0} Value {30 0 0} Characteristic {30 10 0}}
        11_C_0|0|0 {{Part Reference} {20 -10 0} Value {20 0 0} Characteristic {20 10 0}}
        11_C_0|1|0 {{Part Reference} {-40 0 0} Value {20 0 0} Characteristic {20 10 0}}
    }
    variable learned_for ""
    variable texts
    array set texts {}
    # learned from the open design: decap_pitch, offpage_len,
    # sym,out|in|bi (off-page symbol names), rot,<symbol>|left|right
    variable L
    array set L {}
    variable bidir_rx {(SDA|SMB_?DAT|SMBDAT|I2C_?DAT|_DATA?$|_DQ\d|_DQS|^M_?[A-H]_DQ|ESPI_IO|SPI_IO|_IO\d|MDI|_DP$|_DN$|^USB2_?\d*_?[PN]$|SNDW\d*_DATA|HDA_SDIN|1WIRE|ONEWIRE|CEC)}
}

set _sp [file join [file dirname [info script]] style_profile.tcl]
if {[file exists $_sp]} { catch {source -encoding utf-8 $_sp} }
unset _sp

proc ::orcadai::style::is_gnd {n} {
    return [regexp -nocase {(^|_)(A|D|P|S|CHASSIS_|EARTH)?GND(_|[0-9]|$)|^VSS|GND$} $n]
}

# most frequent key of an array of counts, if it has at least min votes
proc ::orcadai::style::mode {arrName min} {
    upvar $arrName a
    set best ""; set n 0; set tot 0
    foreach k [array names a] { incr tot $a($k); if {$a($k) > $n} { set n $a($k); set best $k } }
    return [expr {$tot >= $min ? $best : ""}]
}

# out / in / bi from an off-page symbol name (OFFPAGELEFT-R, OFFPAGE-OUT ...)
proc ::orcadai::style::symclass {name} {
    set u [string toupper $name]
    if {[regexp {BI-?DIR|BOTH|-RL$|I/O} $u]} { return bi }
    if {[regexp {LEFT-R$|OUT} $u]} { return out }
    if {[regexp {LEFT-L$|IN} $u]} { return in }
    return ""
}

# a profile value: learned from the open design when it has enough examples
proc ::orcadai::style::get {k} {
    variable L
    variable P
    if {[info exists L($k)]} { return $L($k) }
    return $P($k)
}

# stub length between a pin and a power (kind power) or ground symbol
# (on a horizontal pin the symbol goes beyond the part's reference text)
proc ::orcadai::style::stub {kind {horizontal 0}} {
    variable P
    if {$horizontal} { return $P(h_rail_stub) }
    return [expr {$kind eq "ground" ? $P(ground_stub) : $P(power_stub)}]
}

proc ::orcadai::style::forget {} { variable learned_for; set learned_for ""; return "style cache cleared" }

proc ::orcadai::style::design_of {page} { return [[$page GetOwner] GetOwner] }

# every page of the design (of the active page)
proc ::orcadai::style::pages {design} {
    set st [DboState]
    set out {}
    set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} { lappend out $pg; set pg [$pit NextPage $st] }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    return $out
}

proc ::orcadai::style::pkg_key {inst st} {
    set pkg ""
    catch {set pkg [::orcadai::cstr [DboPartInstToDboPlacedInst $inst] GetSourcePackageName]}
    set r 0; set m 0
    catch {set r [$inst GetRotation $st]}
    catch {set m [$inst GetMirror $st]}
    return "$pkg|$r|[expr {$m ? 1 : 0}]"
}

# Learns the text offsets of every 2-pin symbol/rotation of the open design.
proc ::orcadai::style::learn {page} {
    variable learned_for
    variable texts
    variable P
    set design [expr {$page eq "" ? [GetActivePMDesign] : [design_of $page]}]
    if {$design eq "" || $design eq "NULL"} { error "no design is open in Capture" }
    set dname [::orcadai::cstr $design GetName]
    if {$learned_for eq $dname} return
    variable L
    array unset texts
    array unset L
    set st [DboState]
    array set votes {}
    array set gaps {}; array set olen {}; array set osym {}; array set orot {}
    foreach pg [pages $design] {
        # decoupling capacitors: top pin of every vertical C with ground below
        array unset tops
        set it [$pg NewPartInstsIter $st]
        set inst [$it NextPartInst $st]
        while {$inst != "NULL"} {
            set np 0
            set pins {}
            set pit [$inst NewPinsIter $st]
            set pin [$pit NextPin $st]
            while {$pin != "NULL"} {
                incr np
                lappend pins [concat [::orcadai::pt $pin GetOffsetHotSpot $st] [list [::orcadai::netname $pin $st]]]
                set pin [$pit NextPin $st]
            }
            catch {delete_DboPartInstPinsIter $pit}
            if {$np == 2} {
                lassign [lindex $pins 0] ax ay an
                lassign [lindex $pins 1] bx by bn
                if {$ax ne "" && $ax == $bx && [string match -nocase *_C_* "[pkg_key $inst $st]_"]} {
                    if {$ay < $by} { set up [list $ax $ay]; set dn $bn } else { set up [list $bx $by]; set dn $an }
                    if {[is_gnd $dn]} { lappend tops([lindex $up 1]) [lindex $up 0] }
                }
            }
            if {$np == 2 && [::orcadai::prop $inst ORCADAI_PLACED] ne "1"} {
                set key [pkg_key $inst $st]
                if {![catch {set dit [$inst NewDisplayPropsIter $st]}]} {
                    set dp [$dit NextProp $st]
                    while {$dp != "NULL"} {
                        set nm [::orcadai::cstr $dp GetName]
                        lassign [::orcadai::pt $dp GetLocation $st] x y
                        set r 0; catch {set r [$dp GetRotation $st]}
                        if {$x ne ""} { incr votes([list $key $nm "$x $y $r"]) }
                        set dp [$dit NextProp $st]
                    }
                    catch {delete_DboDisplayPropsIter $dit}
                }
            }
            set inst [$it NextPartInst $st]
        }
        catch {delete_DboPagePartInstsIter $it}
        foreach y [array names tops] {
            set xs [lsort -integer $tops($y)]
            for {set i 1} {$i < [llength $xs]} {incr i} {
                set g [expr {[lindex $xs $i] - [lindex $xs [expr {$i - 1}]]}]
                if {$g >= 30 && $g <= 100} { incr gaps($g) }
            }
        }
        # off-page connectors: symbol, which end of its wire, wire length
        array unset ends
        set it [$pg NewWiresIter $st]
        set w [$it NextWire $st]
        while {$w != "NULL"} {
            set a [::orcadai::pt $w GetStartPoint $st]
            set b [::orcadai::pt $w GetEndPoint $st]
            lappend ends($a) $b
            lappend ends($b) $a
            set w [$it NextWire $st]
        }
        catch {delete_DboPageWiresIter $it}
        set it [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]
        set o [$it NextOffPageConnector $st]
        while {$o != "NULL"} {
            set sym [::orcadai::cstr $o GetSourceSymbolName]
            incr osym($sym)
            set h [::orcadai::pt $o GetOffsetHotSpot $st]
            if {[info exists ends($h)] && [llength $ends($h)] == 1} {
                lassign $h hx hy
                lassign [lindex $ends($h) 0] ex ey
                set len [expr {abs($hx - $ex) + abs($hy - $ey)}]
                if {$len >= 10 && $len <= 200} { incr olen($len) }
                if {$hy == $ey && $hx != $ex} {
                    set side [expr {$hx > $ex ? "right" : "left"}]
                    set r 0; set m 0
                    catch {set r [$o GetRotation $st]}
                    catch {set m [$o GetMirror $st]}
                    # a mirrored connector looks like one turned half way
                    incr orot($sym|$side|[expr {($r + ($m ? 2 : 0)) % 4}])
                }
            }
            set o [$it NextOffPageConnector $st]
        }
        catch {delete_DboPageOffPageConnectorsIter $it}
    }
    set v [mode gaps 20]; if {$v ne ""} { set L(decap_pitch) $v }
    set v [mode olen 20]; if {$v ne ""} { set L(offpage_len) $v }
    foreach k [array names osym] {
        set c [symclass $k]
        if {$c eq ""} continue
        if {![info exists best_sym($c)] || $osym($k) > $osym($best_sym($c))} { set best_sym($c) $k }
    }
    foreach c [array names best_sym] { set L(sym,$c) $best_sym($c) }
    foreach k [array names orot] {
        lassign [split $k |] sym side r
        set kk "rot,$sym|$side"
        if {![info exists rbest($kk)] || $orot($k) > [lindex $rbest($kk) 1]} { set rbest($kk) [list $r $orot($k)] }
    }
    foreach kk [array names rbest] { if {[lindex $rbest($kk) 1] >= 5} { set L($kk) [lindex $rbest($kk) 0] } }
    # dominant offset per key/prop
    array set best {}
    foreach k [array names votes] {
        lassign $k key nm xyr
        set n $votes($k)
        if {![info exists best([list $key $nm])] || $n > [lindex $best([list $key $nm]) 1]} {
            set best([list $key $nm]) [list $xyr $n]
        }
    }
    foreach k [array names best] {
        lassign $k key nm
        lassign $best($k) xyr n
        if {$n >= $P(min_text_votes)} { dict set texts($key) $nm $xyr }
    }
    set learned_for $dname
}

# Moves the reference/value/characteristic... texts of a freshly placed part
# to the design's usual offsets. Returns the number of texts moved.
proc ::orcadai::style::apply_texts {page inst} {
    variable texts
    variable default_texts
    learn $page
    set st [DboState]
    set key [pkg_key $inst $st]
    set want {}
    if {[info exists texts($key)]} { set want $texts($key) } elseif {[dict exists $default_texts $key]} { set want [dict get $default_texts $key] }
    if {![llength $want]} { return 0 }
    set moved 0
    set dit [$inst NewDisplayPropsIter $st]
    set dp [$dit NextProp $st]
    set dps {}
    while {$dp != "NULL"} { lappend dps $dp; set dp [$dit NextProp $st] }
    catch {delete_DboDisplayPropsIter $dit}
    foreach dp $dps {
        set nm [::orcadai::cstr $dp GetName]
        if {![dict exists $want $nm]} continue
        lassign [dict get $want $nm] x y r
        catch {$dp SetRotation $r}
        $dp SetLocation [DboTclHelper_sMakeCPoint $x $y]
        catch {$dp SetBoundingBoxDirty 1}
        incr moved
    }
    catch {$inst MarkModified}
    return $moved
}

# ------------------------------------------------------------- references

proc ::orcadai::style::split_ref {ref} {
    variable P
    set types [join $P(ref_types) |]
    if {[regexp "^(\[A-Z0-9_\]*?)($types)(\[0-9\]+)\$" $ref -> blk t n]} { return [list $blk $t $n] }
    return {}
}

# The prefix family new parts of type $t get on this page: the one most parts
# of that type on the page use, else the block prefix of the page's other parts.
proc ::orcadai::style::page_prefix {page t} {
    set st [DboState]
    array set same {}; array set any {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        if {[::orcadai::prop $inst ORCADAI_PLACED] ne "1"} {
            set s [split_ref [::orcadai::cstr $inst GetReference]]
            if {[llength $s]} {
                lassign $s blk tt n
                if {$tt eq $t} { incr same($blk) }
                if {$tt in {R C}} { incr any($blk) }
            }
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    foreach arr {same any} {
        set bestb ""; set bestn 0
        foreach b [array names $arr] {
            set n [set ${arr}($b)]
            if {$n > $bestn} { set bestn $n; set bestb $b }
        }
        if {$bestn > 0} { return $bestb }
    }
    return ""
}

# highest "<prefix><digits>" used anywhere in the design, plus one
proc ::orcadai::style::number_after {page prefix} {
    set st [DboState]
    set max 0
    foreach pg [pages [design_of $page]] {
        set it [$pg NewPartInstsIter $st]
        set inst [$it NextPartInst $st]
        while {$inst != "NULL"} {
            if {[regexp "^${prefix}(\\d+)\$" [::orcadai::cstr $inst GetReference] -> n]} {
                scan $n %d n
                if {$n > $max} { set max $n }
            }
            set inst [$it NextPartInst $st]
        }
        catch {delete_DboPagePartInstsIter $it}
    }
    return "$prefix[expr {$max + 1}]"
}

# replaces template.tcl's version: "R" becomes "<page block>R" before numbering
proc ::orcadai::next_reference {page prefix} {
    if {$prefix in $::orcadai::style::P(ref_types)} {
        set prefix "[::orcadai::style::page_prefix $page $prefix]$prefix"
    }
    return [::orcadai::style::number_after $page $prefix]
}

# ------------------------------------------------------------- off-page

# Which off-page symbol a net gets on this page: out (this page drives it,
# OFFPAGELEFT-R), in (OFFPAGELEFT-L) or bi (OFFPAGE BI-DIRECTIONAL).
# auto: opposite of the connectors the net already has on other pages, else
# bi for two-way signal names, else out when the net name starts with the
# page's main device (PCH_ on a PCH page, EC_ on an EC page ...), else in.
proc ::orcadai::style::offpage_dir {page net {dir auto}} {
    variable bidir_rx
    if {$dir in {in out bi}} { return $dir }
    learn $page
    set st [DboState]
    set others {}
    foreach pg [pages [design_of $page]] {
        if {[::orcadai::cstr $pg GetName] eq [::orcadai::cstr $page GetName]} continue
        set it [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]
        set o [$it NextOffPageConnector $st]
        while {$o != "NULL"} {
            if {[string equal -nocase [::orcadai::cstr $o GetName] $net]} { lappend others [::orcadai::cstr $o GetSourceSymbolName] }
            set o [$it NextOffPageConnector $st]
        }
        catch {delete_DboPageOffPageConnectorsIter $it}
    }
    set cls {}
    foreach o $others { lappend cls [symclass $o] }
    if {"bi" in $cls} { return bi }
    if {"out" in $cls} { return in }
    if {"in" in $cls} { return out }
    if {[regexp -nocase $bidir_rx $net]} { return bi }
    set pname [string toupper [::orcadai::cstr $page GetName]]
    set pfx [string toupper [lindex [split $net _] 0]]
    if {[string length $pfx] >= 2 && [regexp "(^|\[^A-Z\])$pfx" [regsub {^[0-9]+_} $pname {}]]} { return out }
    return in
}

# symbol name and number of quarter turns for an off-page connector at the
# end of a stub; side: left (stub goes left from the pin) or right
proc ::orcadai::style::offpage_shape {dir side} {
    variable L
    # the design's own symbol for that direction, else the OFFPAGELEFT family
    switch $dir {
        out { set sym OFFPAGELEFT-R; set rot [expr {$side eq "right" ? 2 : 0}] }
        in  { set sym OFFPAGELEFT-L; set rot [expr {$side eq "left" ? 2 : 0}] }
        default { set sym {OFFPAGE BI-DIRECTIONAL}; set rot [expr {$side eq "left" ? 2 : 0}] }
    }
    if {[info exists L(sym,$dir)]} { set sym $L(sym,$dir) }
    # how the design turns that symbol at that end of a wire
    if {[info exists L(rot,$sym|$side)]} {
        set rot $L(rot,$sym|$side)
    } elseif {![string match OFFPAGE*LEFT* $sym] && ![string match {OFFPAGE BI*} $sym]} {
        set rot [expr {$side eq "left" ? 2 : 0}]
    }
    return [list $sym $rot]
}

proc ::orcadai::style::describe {} {
    variable P
    variable learned_for
    variable texts
    variable L
    set out "style profile: [array get P]\nlearned from: [expr {$learned_for eq {} ? {(not yet)} : $learned_for}]"
    foreach k [lsort [array names L]] { append out "\n  learned $k = $L($k)" }
    foreach k [lsort [array names texts]] { append out "\n  $k $texts($k)" }
    return $out
}

# ------------------------------------------------------------ server tools

source -encoding utf-8 [file join [file dirname [info script]] StyleDump.tcl]
set ::style::out_dir [file join $::orcadai::srv::dir style]

proc ::orcadai::srv::t_style_dump {} { return [::style::dump] }
proc ::orcadai::srv::t_style_info {} {
    ::orcadai::style::learn ""
    return [::orcadai::style::describe]
}
namespace eval ::orcadai::srv {
    dict set tools style_dump {0 0}
    dict set tools style_info {0 0}
}

# ------------------------------------------------------------ pull-up column
#
# Engineers keep pull-ups and pull-downs away from the IC (98% / 91% more than
# 1 in from the pin) and stack them in a column: horizontal resistors 0.2 in
# apart, the rail ends joined by a vertical bus with one power (or ground)
# symbol, the signal ends going out by net name. A new pull-up joins the end of
# such a column on the page when there is one for the same rail.

# Columns on the page for a rail: {railx busx pitch lasty side n refs}
# railx/busx: x of the resistors' rail pins and of the bus; side: -1 when the
# rail pin is the left pin, 1 when it is the right one; lasty: lowest rail pin.
proc ::orcadai::style::pull_columns {page rail} {
    set st [DboState]
    array set col {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set pins {}
        set pit [$inst NewPinsIter $st]
        set pin [$pit NextPin $st]
        while {$pin != "NULL"} {
            lappend pins [concat [::orcadai::pt $pin GetOffsetHotSpot $st] [list [::orcadai::netname $pin $st]]]
            set pin [$pit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $pit}
        if {[llength $pins] == 2} {
            lassign [lindex $pins 0] ax ay an
            lassign [lindex $pins 1] bx by bn
            if {$ax ne "" && $ay == $by && $ax != $bx} {
                foreach {rx rn sx sn} [list $ax $an $bx $bn $bx $bn $ax $an] {
                    if {[string equal -nocase $rn $rail] && ![string equal -nocase $sn $rail]} {
                        set side [expr {$rx > $sx ? 1 : -1}]
                        lappend col($rx|$side) [list $ay [::orcadai::cstr $inst GetReference]]
                    }
                }
            }
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    # vertical wires of the rail net, for the bus
    set vw {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        if {[string equal -nocase [::orcadai::cstr $w GetNetName] $rail]} {
            lassign [::orcadai::pt $w GetStartPoint $st] x1 y1
            lassign [::orcadai::pt $w GetEndPoint $st] x2 y2
            if {$x1 == $x2} { lappend vw [list $x1 [expr {min($y1,$y2)}] [expr {max($y1,$y2)}]] }
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    set out {}
    foreach k [array names col] {
        lassign [split $k |] rx side
        set l [lsort -integer -index 0 $col($k)]
        if {[llength $l] < 2} continue
        set ys {}; foreach e $l { lappend ys [lindex $e 0] }
        array unset gp
        for {set i 1} {$i < [llength $ys]} {incr i} { incr gp([expr {[lindex $ys $i] - [lindex $ys [expr {$i - 1}]]}]) }
        set pitch [mode gp 1]
        if {$pitch eq "" || $pitch < 10 || $pitch > 60} continue
        # the bus: a vertical rail wire just outside the rail pins, reaching the lowest one
        set lasty [lindex $ys end]
        set busx ""
        foreach v $vw {
            lassign $v x y1 y2
            set dx [expr {($x - $rx) * $side}]
            if {$dx > 0 && $dx <= 200 && $y1 <= $lasty && $y2 >= $lasty} {
                if {$busx eq "" || $dx < ($busx - $rx) * $side} { set busx $x }
            }
        }
        if {$busx eq ""} continue
        set refs {}; foreach e $l { lappend refs [lindex $e 1] }
        lappend out [list $rx $busx $pitch $lasty $side [llength $l] $refs]
    }
    # the longest column first
    return [lsort -integer -decreasing -index 5 $out]
}

# Where the net name of the column's last resistor sits: {endx aliasx} of the
# wire on its signal pin, or {} when it has none.
proc ::orcadai::style::row_signal_end {page lastref rail} {
    set st [DboState]
    if {[catch {set inst [::orcadai::find_part $page $lastref $st]}]} { return {} }
    set pit [$inst NewPinsIter $st]
    set pin [$pit NextPin $st]
    set sp {}
    while {$pin != "NULL"} {
        if {![string equal -nocase [::orcadai::netname $pin $st] $rail]} { set sp [::orcadai::pt $pin GetOffsetHotSpot $st] }
        set pin [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    if {![llength $sp]} { return {} }
    lassign $sp px py
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    set out {}
    while {$w != "NULL" && ![llength $out]} {
        set a [::orcadai::pt $w GetStartPoint $st]
        set b [::orcadai::pt $w GetEndPoint $st]
        if {($a eq $sp || $b eq $sp) && [lindex $a 1] == [lindex $b 1]} {
            set e [expr {$a eq $sp ? $b : $a}]
            set ax ""
            catch {
                set ait [$w NewAliasesIter $st]
                set al [$ait NextAlias $st]
                if {$al != "NULL"} { set ax [lindex [::orcadai::pt $al GetLocation $st] 0] }
                catch {delete_DboWireAliasesIter $ait}
            }
            set out [list [lindex $e 0] $ax]
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    return $out
}

# Places a pull-up (kind power) or pull-down (kind ground) at the bottom of the
# page's column for that rail. Returns "" when there is no usable column, so
# the caller falls back to placing the part next to the pin.
proc ::orcadai::style::pull_to_column {ref pin lib part value rail props} {
    set st [DboState]
    set page [GetActivePage]
    ::orcadai::guard $page
    set cols [pull_columns $page $rail]
    if {![llength $cols]} { return "" }
    # an unconnected or unnamed target pin is left to the normal placement
    if {[catch {set net [::orcadai::target_net_name $ref $pin ""]}]} { return "" }
    # horizontal shape of the part
    set key "$lib|$part|h"
    if {(![info exists ::orcadai::geom($key)] || [llength $::orcadai::geom($key)] < 4) && [catch {
        set obs [::orcadai::obstacles $page $st]
        lassign [::orcadai::page_size $page] W H
        lassign [::orcadai::find_pin $page $ref $pin $st] tinst tpin
        lassign [::orcadai::pin_geom $tpin $st] tx ty tdx tdy
        lassign [::orcadai::find_spot $obs [list [list -60 -60 60 60]] $tx $ty $tdx $tdy 800 $W $H] px py
        set ::orcadai::geom($key) [::orcadai::probe_geom $page $st $lib $part $px $py h]
    } e]} { return "NOT IN COLUMN: could not measure the part ($e)" }
    lassign $::orcadai::geom($key) nrot rel_bbox rel_pins rel_full
    set al [::orcadai::alias_len $net]
    foreach c $cols {
        lassign $c rx busx pitch lasty side n refs
        set y [expr {$lasty + $pitch}]
        # rail pin of the new part: the pin on the column's rail side
        set rp ""; set sp ""
        foreach p $rel_pins {
            lassign $p num hx hy dx dy
            if {$dx == $side} { set rp $p } else { set sp $p }
        }
        if {$rp eq "" || $sp eq ""} continue
        set gx [expr {$rx - [lindex $rp 1]}]
        set gy [expr {$y - [lindex $rp 2]}]
        set sx [expr {$gx + [lindex $sp 1]}]
        # the signal stub ends where the row above ends, with the net name at
        # the same x, so the names stay in one column
        set ex [expr {$sx - $side * ($al + 10)}]
        set ax ""
        lassign [row_signal_end $page [lindex $refs end] $rail] pex pax
        if {$pex ne "" && ($pex - $sx) * (-$side) >= $al} { set ex $pex; set ax $pax }
        if {$ax eq "" || ($ax - $sx) * (-$side) < 0} { set ax [expr {$side < 0 ? $sx + 10 : $ex + 10}] }
        # room for the part, its texts, the signal stub with its name, the
        # rail stub and the bus extension
        set x1 [expr {min($ex, $busx) + ($busx < $ex ? 1 : 0)}]
        set x2 [expr {max($ex, $busx) - ($busx > $ex ? 1 : 0)}]
        set blk [::orcadai::occupied $page $st $x1 [expr {$y - 8}] $x2 [expr {$y + 8}]]
        if {$blk eq ""} { set blk [::orcadai::occupied $page $st $busx [expr {$lasty + 1}] $busx [expr {$y + 8}]] }
        if {$blk ne ""} { lappend why "below [lindex $refs end]: $blk"; continue }
        set before [::orcadai::all_ids $page $st]
        if {[catch {
            set id [::orcadai::place_part $page $st $lib $part $gx $gy $nrot]
            set inst [::orcadai::inst_by_id $page $st $id]
            set oldref [::orcadai::cstr $inst GetReference]
            if {[regexp {^([A-Za-z_]+)\?$} $oldref -> pfx]} { ::orcadai::set_prop $inst "Part Reference" [::orcadai::next_reference $page $pfx] }
            if {$value ne ""} { ::orcadai::set_prop [::orcadai::inst_by_id $page $st $id] Value $value }
            foreach {pn pv} $props { ::orcadai::set_prop [::orcadai::inst_by_id $page $st $id] $pn $pv }
            ::orcadai::set_prop [::orcadai::inst_by_id $page $st $id] ORCADAI_PLACED 1
            catch {apply_texts $page [::orcadai::inst_by_id $page $st $id]}
            set inst [::orcadai::inst_by_id $page $st $id]
            set m [::orcadai::measure_inst $inst $st]
            lassign [lindex $m 0] lx ly
            set r [::orcadai::cstr $inst GetReference]
            set rnum ""; set snum ""
            foreach p [lindex $m 2] {
                lassign $p num hx hy dx dy
                if {$hx == $rx && $hy == $y} { set rnum $num } else { set snum $num }
            }
            if {$rnum eq ""} { error "part landed elsewhere: rail pin not at ($rx,$y)" }
            UnSelectAll
            PlaceWire [::orcadai::uu $page $rx] [::orcadai::uu $page $y] [::orcadai::uu $page $busx] [::orcadai::uu $page $y]
            UnSelectAll
            PlaceWire [::orcadai::uu $page $busx] [::orcadai::uu $page $lasty] [::orcadai::uu $page $busx] [::orcadai::uu $page $y]
            UnSelectAll
            set pref "$r@$lx,$ly"
            foreach p [lindex $m 2] { lassign $p num hx hy; if {$num eq $snum} { set shx $hx } }
            PlaceWire [::orcadai::uu $page $shx] [::orcadai::uu $page $y] [::orcadai::uu $page $ex] [::orcadai::uu $page $y]
            UnSelectAll
            PlaceNetAlias [::orcadai::uu $page $ax] [::orcadai::uu $page $y] $net
            UnSelectAll
            set d "signal stub ($shx,$y)-($ex,$y), name at x=$ax"
            ::orcadai::verify_pin_net $page $st $pref $rnum $rail
            ::orcadai::verify_pin_net $page $st $pref $snum $net
            ::orcadai::verify_pin_net $page $st $ref $pin $net
            catch {$page MarkModified}
        } e]} {
            ::orcadai::rollback $page $st $before
            return "NOT IN COLUMN ([join $refs ,]): $e"
        }
        return "OK placed $part '$value' as $r@$lx,$ly in the $rail column below [lindex $refs end] (now [expr {$n + 1}] parts, pitch $pitch): $rnum=$rail by the bus at x=$busx, $snum=$net by name  \[$d\]"
    }
    if {[info exists why]} { return "NOT IN COLUMN: [join $why {; }]" }
    return ""
}
