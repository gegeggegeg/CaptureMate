# PinList.tcl -- OrCAD Capture 22.1 GPIO table / connector list export
#
# Reads the whole design (read-only) and writes an Excel (.xlsx) workbook:
#   GPIO table   - every GPIO (or every pin) of the chosen chips: ball, net,
#                  external pull-up/down (resistor, value, rail), series
#                  resistors, not-loaded (NL) options and the parts at the
#                  other end. EC chips (GPxx pin names) use the EC GPIO
#                  table columns; other chips use the CPU/PCH GPIO columns.
#   Connectors   - list of connectors (RefDes, part number, value, page,
#                  NL) and every connector pin with its net and the chip
#                  pins at the other end.
# Columns that need firmware or a designer's judgement (direction, default
# level, EC settings, function) are left empty.
#
# Started from Tools > Pin List Export... or ::pinlist::show
# Loaded by capAutoLoad/zzPinListInit.tcl (source -encoding utf-8).

namespace eval ::pinlist {
    variable version 1.0
    variable gpioOnly 1
    variable mode gpio
    variable board ""
}

# ------------------------------------------------------------------ helpers

proc ::pinlist::cstr {obj method args} {
    set c [DboTclHelper_sMakeCString]
    $obj $method {*}$args $c
    return [DboTclHelper_sGetConstCharPtr $c]
}

proc ::pinlist::prop {obj name} {
    set c [DboTclHelper_sMakeCString $name]
    set v [DboTclHelper_sMakeCString]
    if {[catch {$obj GetEffectivePropStringValue $c $v}]} { return "" }
    return [DboTclHelper_sGetConstCharPtr $v]
}

proc ::pinlist::netname {obj st} {
    if {[catch {set n [$obj GetNet $st]}] || $n == "NULL"} { return "" }
    return [cstr $n GetNetName]
}

proc ::pinlist::log {msg} {
    catch {DboState_WriteToSessionLog [DboTclHelper_sMakeCString "PinList: $msg"]}
}

proc ::pinlist::is_auto {name} { return [regexp {^N\d{3,}$} $name] }
proc ::pinlist::is_gnd {name} { return [regexp -nocase {^(0|A?GND\w*|D?GND\w*|PGND\w*|\w*_GND|VSS\w*|GND_\w+)$} $name] }

# ------------------------------------------------------------------ reading

# parts(ref)      dict: value pn pins {{num name netkey page} ...} pages {..} npins
# netPins(key)    list of {ref num}
# netName(key)    display name
# power(key)      1 for power/ground nets (power symbol on it, or a GND name)
proc ::pinlist::read_design {{progress ""}} {
    variable parts; variable netPins; variable netName; variable power; variable design; variable pageSch
    foreach v {parts netPins netName power pageSch} { catch {unset $v}; array set $v {} }
    if {[catch {set d [GetActivePMDesign]}] || $d eq "" || $d eq "NULL"} {
        error "請先開啟一個設計（No design is open）"
    }
    set design [cstr $d GetName]
    set st [DboState]
    set total 0
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} { incr total; set pg [$pit NextPage $st] }
        set v [$sit NextView $st]
    }
    set n 0
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set schname [cstr $sch GetName]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set page [cstr $pg GetName]
            set pageSch($page) $schname
            incr n
            if {$progress ne ""} { catch {{*}$progress "讀取第 $n / $total 頁"} }
            read_page $pg $page $st
            set pg [$pit NextPage $st]
        }
        set v [$sit NextView $st]
    }
    return $n
}

proc ::pinlist::key {page net} {
    if {[is_auto $net]} { return "${page}::$net" }
    return $net
}

proc ::pinlist::read_page {pg page st} {
    variable parts; variable netPins; variable netName; variable power
    set it [$pg NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set ref [cstr $inst GetReference]
        if {![info exists parts($ref)]} {
            set pn [prop $inst Part_Number]
            if {$pn eq ""} { set pn [prop $inst PN] }
            set parts($ref) [dict create value [cstr $inst GetPartValue] pn $pn pins {} pages {}]
        }
        set pins [dict get $parts($ref) pins]
        set pit [$inst NewPinsIter $st]
        set pin [$pit NextPin $st]
        while {$pin != "NULL"} {
            set num [cstr $pin GetPinNumber]
            set name [cstr $pin GetPinName]
            set net [netname $pin $st]
            set nc 0
            catch {set nc [expr {[$pin GetIsNoConnect $st] ? 1 : 0}]}
            set k ""
            if {$net ne ""} {
                set k [key $page $net]
                set netName($k) $net
                lappend netPins($k) [list $ref $num]
                if {[is_gnd $net]} { set power($k) 1 }
            }
            lappend pins [list $num $name $k $page $nc]
            set pin [$pit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $pit}
        dict set parts($ref) pins $pins
        set pgs [dict get $parts($ref) pages]
        if {[lsearch -exact $pgs $page] < 0} { lappend pgs $page; dict set parts($ref) pages $pgs }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    catch {
        set it [$pg NewGlobalsIter $st]
        set o [$it NextGlobal $st]
        while {$o != "NULL"} { set power([cstr $o GetName]) 1; set o [$it NextGlobal $st] }
        catch {delete_DboPageGlobalsIter $it}
    }
}

# ------------------------------------------------------------------ parts

proc ::pinlist::npins {ref} { variable parts; return [llength [dict get $parts($ref) pins]] }

# "NL/10K", "DNP", "DNI ..." -> not loaded
proc ::pinlist::loaded {ref} {
    variable parts
    set v [string toupper [dict get $parts($ref) value]]
    return [expr {![regexp {^\s*(NL|DNP|DNI|NC)\b} $v] && [string first "NL/" $v] < 0}]
}

proc ::pinlist::is_res {ref} {
    variable parts
    if {[npins $ref] != 2} { return 0 }
    if {![regexp {R\d+[A-Z]?$} $ref]} { return 0 }
    return [expr {![regexp -nocase {[0-9.]\s*[pnuµm]?F\b|[0-9.]\s*[nuµm]?H\b} [dict get $parts($ref) value]]}]
}

proc ::pinlist::is_passive {ref} {
    variable parts
    if {[is_res $ref]} { return 1 }
    if {[npins $ref] != 2} { return 0 }
    if {[regexp {(^|[A-Z])(C|L|FB|B)\d+[A-Z]?$} $ref]} { return 1 }
    return [regexp -nocase {[0-9.]\s*[pnuµm]?F\b|[0-9.]\s*[nuµm]?H\b} [dict get $parts($ref) value]]
}

# 2-pin parts a signal passes through: ferrite beads, inductors, series caps
proc ::pinlist::is_link {ref} {
    variable parts
    if {[npins $ref] != 2 || [is_res $ref]} { return 0 }
    if {[regexp {(^|[A-Z])(L|FB|B|FL)\d+[A-Z]?$} $ref]} { return 1 }
    if {[regexp {(^|[A-Z])C\d+[A-Z]?$} $ref]} { return 1 }
    return [regexp -nocase {[0-9.]\s*[nuµm]?H\b|[0-9.]\s*[pnuµm]?F\b} [dict get $parts($ref) value]]
}

proc ::pinlist::is_cap {ref} {
    variable parts
    if {[npins $ref] != 2} { return 0 }
    if {[regexp {(^|[A-Z])C\d+[A-Z]?$} $ref]} { return 1 }
    return [regexp -nocase {[0-9.]\s*[pnuµm]F?\b|[0-9.]\s*[pnuµm]?F\b} [dict get $parts($ref) value]]
}

proc ::pinlist::is_power_key {k} {
    variable power; variable netName
    if {$k eq ""} { return 0 }
    return [expr {[info exists power($k)] || [info exists power($netName($k))]}]
}

# A supply reached from net k through installed <=100 ohm resistors or beads
# (a pull-up fed through a 0 ohm). Returns {rail via} or "".
proc ::pinlist::supply_of {k} {
    variable netPins; variable netName
    set seen [dict create $k 1]
    set queue [list [list $k {}]]
    for {set d 0} {$d < 3 && [llength $queue]} {incr d} {
        set next {}
        foreach q $queue {
            lassign $q nk via
            foreach rp $netPins($nk) {
                lassign $rp ref num
                if {![loaded $ref]} continue
                set ok 0
                if {[is_res $ref]} { set o [ohms $ref]; set ok [expr {$o ne "" && $o <= 100}] } elseif {[is_link $ref] && ![is_cap $ref]} { set ok 1 }
                if {!$ok} continue
                set ok2 [lindex [other $ref $num] 2]
                if {$ok2 eq "" || [dict exists $seen $ok2]} continue
                dict set seen $ok2 1
                if {[is_power_key $ok2]} { return [list $netName($ok2) [concat $via $ref]] }
                lappend next [list $ok2 [concat $via $ref]]
            }
        }
        set queue $next
    }
    return ""
}

# resistance in ohms ("" when unknown)
proc ::pinlist::ohms {ref} {
    variable parts
    set v [string toupper [string trim [dict get $parts($ref) value]]]
    regsub {^(NL|DNP|DNI)\s*/\s*} $v "" v
    if {[regexp {^(\d+)([KMR])(\d+)} $v -> a m b]} { set num "$a.$b"; set mul $m
    } elseif {[regexp {^([\d.]+)\s*([KMR]?)} $v -> num mul]} {
    } else { return "" }
    if {$num eq "" || $num eq "."} { return "" }
    switch -- $mul { K { return [expr {$num * 1e3}] } M { return [expr {$num * 1e6}] } default { return [expr {double($num)}] } }
}

proc ::pinlist::rval {ref} {
    variable parts
    return [string trim [dict get $parts($ref) value]]
}

# the other pin of a 2-pin part
proc ::pinlist::other {ref num} {
    variable parts
    foreach p [dict get $parts($ref) pins] { if {[lindex $p 0] ne $num} { return $p } }
    return ""
}

proc ::pinlist::pinname_of {ref num} {
    variable parts
    foreach p [dict get $parts($ref) pins] { if {[lindex $p 0] eq $num} { return [lindex $p 1] } }
    return ""
}

proc ::pinlist::pintext {ref num} {
    set n [pinname_of $ref $num]
    if {$n eq "" || $n eq $num || [string is integer -strict $n]} { return "${ref}.${num}" }
    return "${ref}.${num} $n"
}

# ------------------------------------------------------------------ analysis

# What hangs on a pin's net:
#   pulls     installed resistors > 100 ohm to a power/ground net
#   nl        not-loaded resistors to a power/ground net
#   series    installed resistors <= 100 ohm the net was followed through
#   branches  installed resistors > 100 ohm to another signal net
#   ends      pins of other (non-passive) parts on the net or past the series resistors
#   nets      the net names reached
proc ::pinlist::analyse {selfRef selfNum k} {
    variable netPins; variable netName; variable power; variable parts
    set res [dict create pulls {} nl {} series {} branches {} ends {} nets {}]
    if {$k eq ""} { return $res }
    if {[info exists power($k)] || [info exists power($netName($k))]} {
        dict set res power 1
        return $res
    }
    set seen [dict create $k 1]
    set queue [list $k]
    set nets [list $netName($k)]
    set depth 0
    while {[llength $queue] && $depth < 4} {
        set next {}
        foreach nk $queue {
            foreach rp $netPins($nk) {
                lassign $rp ref num
                if {$ref eq $selfRef && $num eq $selfNum} continue
                if {[is_res $ref]} {
                    set o [other $ref $num]
                    set ok [lindex $o 2]
                    set onet [expr {$ok ne "" ? $netName($ok) : "(未接)"}]
                    set isPow [expr {$ok ne "" && ([info exists power($ok)] || [info exists power($onet)])}]
                    set fed ""
                    if {!$isPow && $ok ne "" && [loaded $ref]} {
                        set ohm0 [ohms $ref]
                        if {$ohm0 eq "" || $ohm0 > 100} {
                            set sp [supply_of $ok]
                            if {$sp ne ""} { set isPow 1; set fed " \[供電經 [join [lindex $sp 1] {、}]\]"; set onet [lindex $sp 0] }
                        }
                    }
                    set dir [expr {[is_gnd $onet] ? "PD" : "PU"}]
                    set here "[expr {$nk ne $k ? " \[在 $netName($nk)\]" : ""}]$fed"
                    if {![loaded $ref]} {
                        if {$isPow} { dict lappend res nl "$dir $ref [rval $ref] → $onet$here" } else { dict lappend res branches "$ref [rval $ref] → $onet \[NL 未裝\]" }
                        continue
                    }
                    set ohm [ohms $ref]
                    if {$isPow} {
                        dict lappend res pulls "$dir $ref [rval $ref] → $onet$here"
                    } elseif {$ohm ne "" && $ohm <= 100 && $ok ne "" && ![dict exists $seen $ok]} {
                        dict set seen $ok 1
                        lappend next $ok
                        lappend nets $onet
                        dict lappend res series "$ref [rval $ref]"
                    } elseif {$ok ne "" && ![dict exists $seen $ok]} {
                        dict lappend res branches "$ref [rval $ref] → $onet"
                    }
                } elseif {[is_link $ref]} {
                    # bead / inductor / series cap: follow unless the far side is a supply or ground
                    if {![loaded $ref]} continue
                    set o [other $ref $num]
                    set ok [lindex $o 2]
                    if {$ok eq "" || [is_power_key $ok] || [dict exists $seen $ok]} continue
                    dict set seen $ok 1
                    lappend next $ok
                    lappend nets $netName($ok)
                    dict lappend res series "$ref [rval $ref]"
                } elseif {![is_passive $ref]} {
                    dict lappend res ends "[pintext $ref $num][expr {[loaded $ref] ? "" : " \[NL\]"}]"
                }
            }
        }
        set queue $next
        incr depth
    }
    dict set res nets [lsort -unique $nets]
    return $res
}

proc ::pinlist::pulltext {a} {
    if {[dict exists $a power]} { return "N/A (Power/GND)" }
    set p [dict get $a pulls]
    if {![llength $p]} { return "" }
    # a pull-up and a pull-down on the same node is a divider (e.g. HWM sensing)
    set up [lsearch -all -inline $p "PU *"]; set dn [lsearch -all -inline $p "PD *"]
    if {[llength $up] && [llength $dn]} {
        return "分壓（非上下拉）：\n[join [lmap x $p {string range $x 3 end}] \n]"
    }
    return [join $p \n]
}

# ------------------------------------------------------------------ GPIO naming

# EC pin names carry "GPA0"-style tokens; CPU / PCH GPIOs are named GPP_xx / GPD
proc ::pinlist::is_ec {ref} {
    variable parts
    foreach p [dict get $parts($ref) pins] {
        foreach t [split [lindex $p 1] /] { if {[regexp {^GP[A-Z]\d$} $t]} { return 1 } }
    }
    return 0
}

proc ::pinlist::gpio_name {pinname ec} {
    foreach t [split $pinname /] {
        set t [string trim $t]
        if {$ec && [regexp {^GP([A-Z])(\d)$} $t -> g b]} { return "GPIO$g$b" }
        if {!$ec && [regexp {^(GPP_\w+|GPD\d+|GPIO\w*)$} $t]} { return $t }
    }
    return ""
}

# chips worth listing: 8 pins or more, not a connector
proc ::pinlist::chips {} {
    variable parts
    set out {}
    foreach ref [lsort -dictionary [array names parts]] {
        if {[npins $ref] < 8 || [is_connector $ref]} continue
        set g 0
        set ec [is_ec $ref]
        foreach p [dict get $parts($ref) pins] { if {[gpio_name [lindex $p 1] $ec] ne ""} { incr g } }
        lappend out [list $ref [dict get $parts($ref) value] [npins $ref] $g]
    }
    return $out
}

# ------------------------------------------------------------------ connectors

# Part numbers matching connector_pn (site_config.tcl) are connectors (sockets,
# headers, slots, jumpers); otherwise a connector-like reference designator.
proc ::pinlist::is_connector {ref} {
    variable parts
    # the CPU symbol carries the socket's part number but is the chip
    if {[regexp {^(CPU|PCH|U)\d+$} $ref]} { return 0 }
    set pn [dict get $parts($ref) pn]
    regsub {^(NL|DNP|DNI)\s*/\s*\$?} $pn "" pn
    set cpn ""
    catch { set cpn [::orcadai::site::get connector_pn] }
    if {$cpn ne "" && [regexp -- $cpn $pn]} { return 1 }
    if {$pn eq "" && [regexp {^(CN|J|CON|JP|P)\d} $ref]} { return 1 }
    return 0
}

proc ::pinlist::connectors {} {
    variable parts
    set out {}
    foreach ref [lsort -dictionary [array names parts]] {
        if {[is_connector $ref]} { lappend out $ref }
    }
    return $out
}

# ------------------------------------------------------------------ sheets
# A sheet is a dict: name headers widths rows (list of lists) freeze autofilter

proc ::pinlist::pin_sort {pins} {
    # ball names like A1 / AB12 / 10: letters then number
    set keyed {}
    foreach p $pins {
        set n [lindex $p 0]
        if {[regexp {^([A-Za-z]*)(\d+)$} $n -> l d]} { lappend keyed [list [string length $l] $l $d $p] } else { lappend keyed [list 9 $n 0 $p] }
    }
    set out {}
    foreach x [lsort -integer -index 0 [lsort -dictionary -index 1 [lsort -integer -index 2 $keyed]]] { lappend out [lindex $x 3] }
    return $out
}

proc ::pinlist::gpio_sort {rows} {
    # rows start with the GPIO name; GPIO rows first in name order
    set g {}; set o {}
    foreach r $rows { if {[lindex $r 0] ne ""} { lappend g $r } else { lappend o $r } }
    return [concat [lsort -dictionary -index 0 $g] $o]
}

proc ::pinlist::ec_sheet {ref board gpioOnly} {
    variable parts; variable netName
    set headers [list "EC\nGPIO" "Pin" "Group" "$board\nNet Name" "I / O / ALT" "Output Def H/L\n@ S5" "動作 Level" \
        "EC要設定\nInt. PULL" "EC 是否可設\nInt. PULL" "EC 要設成\nOD/ PP / Schmitt" "EC 是否可設OD" "Ext. Pull Up/Down" \
        "Comment / Function / Description" "Output Def H/L\n@ S0" "Output Def H/L\n@ S3" "Output Def H/L\n@ G3" "Note"]
    set widths {10 6 8 30 15 16 16 13 13 21 10 34 60 17 17 17 60}
    if {[dict get $parts($ref) value] ne ""} { lset headers 0 "[dict get $parts($ref) value]\nGPIO" }
    set rows {}
    foreach p [dict get $parts($ref) pins] {
        lassign $p num name k page nc
        set g [gpio_name $name 1]
        if {$gpioOnly && $g eq ""} continue
        set net [expr {$k ne "" ? $netName($k) : ($nc ? "X" : "")}]
        set a [analyse $ref $num $k]
        set note [note_text $a $page $name]
        lappend rows [list [expr {$g ne "" ? $g : $name}] $num "" $net "" "" "" "" "" "" "" [pulltext $a] "" "" "" "" $note]
    }
    return [dict create name [string range $ref 0 30] headers $headers widths $widths rows [gpio_sort $rows] freeze B2 wrapCols {11 12 16}]
}

proc ::pinlist::note_text {a page pinname} {
    set l [list "頁：$page" "腳名：$pinname"]
    if {[llength [dict get $a series]]} { lappend l "串阻：[join [dict get $a series] {、}]（網路：[join [dict get $a nets] {、}]）" }
    if {[llength [dict get $a ends]]} { lappend l "端點：[join [lrange [dict get $a ends] 0 11] {、}][expr {[llength [dict get $a ends]] > 12 ? " …" : ""}]" }
    if {[llength [dict get $a branches]]} { lappend l "其他電阻支路：[join [dict get $a branches] {、}]" }
    if {[llength [dict get $a nl]]} { lappend l "NL 選配（未裝）：[join [dict get $a nl] {、}]" }
    return [join $l \n]
}

proc ::pinlist::cpu_sheet {ref gpioOnly} {
    variable parts; variable netName
    set headers {"GPIO" "Ball" "Net" "Symbol Pin Name" "已裝外拉／偏壓" "已裝端點" "串阻／其他阻性支路" "NL選配（未生效）" "本板用途／方向" "Power Well" "頁面"}
    set widths {14 8 30 40 36 40 36 34 30 18 30}
    set rows {}
    foreach p [pin_sort [dict get $parts($ref) pins]] {
        lassign $p num name k page nc
        set g [gpio_name $name 0]
        if {$gpioOnly && $g eq ""} continue
        set net [expr {$k ne "" ? $netName($k) : ($nc ? "NC" : "")}]
        set a [analyse $ref $num $k]
        set ser [concat [dict get $a series] [dict get $a branches]]
        set ends [dict get $a ends]
        if {[llength $ends] > 12} { set ends [concat [lrange $ends 0 11] [list "… 共 [llength $ends] 個"]] }
        lappend rows [list $g $num $net $name [pulltext $a] [join $ends \n] [join $ser \n] [join [dict get $a nl] \n] "" "" $page]
    }
    return [dict create name [string range $ref 0 30] headers $headers widths $widths rows [gpio_sort $rows] freeze C2 wrapCols {3 4 5 6 7}]
}

proc ::pinlist::connector_sheets {refs} {
    variable parts; variable netName
    set list {}
    foreach ref $refs {
        set pd $parts($ref)
        lappend list [list $ref [dict get $pd pn] [dict get $pd value] [npins $ref] [expr {[loaded $ref] ? "Populated" : "NL"}] [join [dict get $pd pages] \n]]
    }
    set s1 [dict create name "Connector_List" headers {"RefDes" "PN" "Value" "Pins" "實裝" "頁面" "功能（人工填）" "TOP／BOTTOM" "備註"} \
        widths {18 18 26 7 11 34 36 12 30} rows $list freeze B2 wrapCols {5}]
    set rows {}
    foreach ref $refs {
        foreach p [pin_sort [dict get $parts($ref) pins]] {
            lassign $p num name k page nc
            set net [expr {$k ne "" ? $netName($k) : ($nc ? "NC" : "")}]
            set a [analyse $ref $num $k]
            set ends [dict get $a ends]
            if {[llength $ends] > 12} { set ends [concat [lrange $ends 0 11] [list "… 共 [llength $ends] 個"]] }
            set ser [concat [dict get $a series] [dict get $a branches]]
            lappend rows [list $ref $num [expr {$name eq $num ? "" : $name}] $net [join $ends \n] [pulltext $a] [join $ser \n] [join [dict get $a nl] \n] $page]
        }
    }
    set s2 [dict create name "Connector_Pins" headers {"RefDes" "Pin" "Pin Name" "Net" "另一端（晶片／零件腳）" "外拉／偏壓" "串阻／其他阻性支路" "NL選配（未生效）" "頁面"} \
        widths {18 7 18 32 44 34 32 30 30} rows $rows freeze C2 wrapCols {4 5 6 7}]
    return [list $s1 $s2]
}

# ------------------------------------------------------------------ xlsx writer

proc ::pinlist::xml {s} { return [string map {& &amp; < &lt; > &gt; \" &quot;} $s] }

proc ::pinlist::colname {i} {
    set s ""
    incr i
    while {$i > 0} { set m [expr {($i - 1) % 26}]; set s [format %c [expr {65 + $m}]]$s; set i [expr {($i - $m - 1) / 26}] }
    return $s
}

proc ::pinlist::sheet_xml {sh} {
    set headers [dict get $sh headers]
    set ncol [llength $headers]
    set x {<?xml version="1.0" encoding="UTF-8" standalone="yes"?>}
    append x {<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">}
    set fr [dict get $sh freeze]
    regexp {^([A-Z]+)(\d+)$} $fr -> fc frow
    set xs 0; foreach ch [split $fc ""] { set xs [expr {$xs * 26 + [scan $ch %c] - 64}] }
    incr xs -1; incr frow -1
    append x "<sheetViews><sheetView workbookViewId=\"0\" zoomScale=\"90\"><pane xSplit=\"$xs\" ySplit=\"$frow\" topLeftCell=\"$fr\" activePane=\"bottomRight\" state=\"frozen\"/></sheetView></sheetViews>"
    append x "<sheetFormatPr defaultRowHeight=\"16\"/><cols>"
    set i 0
    foreach w [dict get $sh widths] { incr i; append x "<col min=\"$i\" max=\"$i\" width=\"$w\" customWidth=\"1\"/>" }
    append x "</cols><sheetData>"
    append x "<row r=\"1\" ht=\"36\" customHeight=\"1\">"
    set c 0
    foreach h $headers { append x "<c r=\"[colname $c]1\" s=\"1\" t=\"inlineStr\"><is><t xml:space=\"preserve\">[xml $h]</t></is></c>"; incr c }
    append x "</row>"
    set wrap [dict get $sh wrapCols]
    set r 1
    foreach row [dict get $sh rows] {
        incr r
        append x "<row r=\"$r\">"
        set c 0
        foreach v $row {
            set st [expr {[lsearch -exact $wrap $c] >= 0 ? 3 : 2}]
            if {$v eq ""} {
                append x "<c r=\"[colname $c]$r\" s=\"$st\"/>"
            } elseif {[string is integer -strict $v] && [string length $v] < 10 && ![string match 0?* $v]} {
                append x "<c r=\"[colname $c]$r\" s=\"$st\"><v>$v</v></c>"
            } else {
                append x "<c r=\"[colname $c]$r\" s=\"$st\" t=\"inlineStr\"><is><t xml:space=\"preserve\">[xml $v]</t></is></c>"
            }
            incr c
        }
        append x "</row>"
    }
    append x "</sheetData>"
    if {$r > 1} { append x "<autoFilter ref=\"A1:[colname [expr {$ncol - 1}]]$r\"/>" }
    append x {<pageMargins left="0.4" right="0.4" top="0.5" bottom="0.5" header="0.3" footer="0.3"/>}
    append x {<pageSetup orientation="landscape" paperSize="9"/>}
    append x "</worksheet>"
    return $x
}

proc ::pinlist::styles_xml {} {
    return {<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<fonts count="3"><font><sz val="11"/><name val="Calibri"/><family val="2"/></font><font><b/><sz val="12"/><color rgb="FFFFFFFF"/><name val="Calibri"/><family val="2"/></font><font><sz val="11"/><name val="Microsoft JhengHei"/><family val="2"/></font></fonts>
<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF7F7F7F"/><bgColor indexed="64"/></patternFill></fill></fills>
<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border><border><left style="thin"><color auto="1"/></left><right style="thin"><color auto="1"/></right><top style="thin"><color auto="1"/></top><bottom style="thin"><color auto="1"/></bottom><diagonal/></border></borders>
<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
<cellXfs count="4">
<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
<xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="top" wrapText="1"/></xf>
<xf numFmtId="0" fontId="2" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center" wrapText="1"/></xf>
<xf numFmtId="0" fontId="2" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center" wrapText="1"/></xf>
</cellXfs>
<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>}
}

proc ::pinlist::dostime {} {
    set t [clock seconds]
    scan [clock format $t -format {%Y %m %d %H %M %S}] {%d %d %d %d %d %d} Y mo d H mi S
    set time [expr {($H << 11) | ($mi << 5) | ($S / 2)}]
    set date [expr {(($Y - 1980) << 9) | ($mo << 5) | $d}]
    return [list $time $date]
}

# files: list of {name text}; writes a zip (deflate) to path
proc ::pinlist::write_zip {path files} {
    lassign [dostime] tm dt
    set fh [open $path wb]
    set central ""
    set off 0
    foreach f $files {
        lassign $f name text
        set data [encoding convertto utf-8 $text]
        set nameb [encoding convertto utf-8 $name]
        set crc [zlib crc32 $data]
        set comp [zlib deflate $data 6]
        set hdr [binary format i 0x04034b50][binary format s 20][binary format s 0x0800][binary format s 8][binary format s $tm][binary format s $dt][binary format i $crc][binary format i [string length $comp]][binary format i [string length $data]][binary format s [string length $nameb]][binary format s 0]
        puts -nonewline $fh $hdr$nameb$comp
        append central [binary format i 0x02014b50][binary format s 20][binary format s 20][binary format s 0x0800][binary format s 8][binary format s $tm][binary format s $dt][binary format i $crc][binary format i [string length $comp]][binary format i [string length $data]][binary format s [string length $nameb]][binary format s 0][binary format s 0][binary format s 0][binary format s 0][binary format i 0][binary format i $off]$nameb
        incr off [expr {[string length $hdr] + [string length $nameb] + [string length $comp]}]
    }
    puts -nonewline $fh $central
    puts -nonewline $fh [binary format i 0x06054b50][binary format s 0][binary format s 0][binary format s [llength $files]][binary format s [llength $files]][binary format i [string length $central]][binary format i $off][binary format s 0]
    close $fh
}

proc ::pinlist::write_xlsx {path sheets} {
    set n [llength $sheets]
    set ct {<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>}
    set wb {<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>}
    set rels {<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">}
    set files {}
    set used {}
    set i 0
    foreach sh $sheets {
        incr i
        set nm [string map {: _ \\ _ / _ ? _ * _ \[ _ \] _} [dict get $sh name]]
        set nm [string range $nm 0 30]
        set base $nm; set k 1
        while {[lsearch -exact $used [string tolower $nm]] >= 0} { set nm "[string range $base 0 27]_[incr k]" }
        lappend used [string tolower $nm]
        append ct "<Override PartName=\"/xl/worksheets/sheet$i.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
        append wb "<sheet name=\"[xml $nm]\" sheetId=\"$i\" r:id=\"rId$i\"/>"
        append rels "<Relationship Id=\"rId$i\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet$i.xml\"/>"
        lappend files [list "xl/worksheets/sheet$i.xml" [sheet_xml $sh]]
    }
    append ct "</Types>"
    append wb "</sheets></workbook>"
    append rels "<Relationship Id=\"rId[incr i]\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/></Relationships>"
    set root {<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>}
    set all [list [list {[Content_Types].xml} $ct] [list _rels/.rels $root] [list xl/workbook.xml $wb] [list xl/_rels/workbook.xml.rels $rels] [list xl/styles.xml [styles_xml]]]
    write_zip $path [concat $all $files]
}

# ------------------------------------------------------------------ export

# refs: chips for the GPIO table; conns: connectors. Returns summary text.
proc ::pinlist::export {path refs conns gpioOnly board} {
    variable design
    set sheets {}
    foreach ref $refs {
        if {[is_ec $ref]} { lappend sheets [ec_sheet $ref $board $gpioOnly] } else { lappend sheets [cpu_sheet $ref $gpioOnly] }
    }
    if {[llength $conns]} { set sheets [concat $sheets [connector_sheets $conns]] }
    if {![llength $sheets]} { error "請至少選一顆晶片或一個連接器" }
    set rows {}
    lappend rows [list "設計" $design]
    lappend rows [list "產生時間" [clock format [clock seconds] -format {%Y-%m-%d %H:%M}]]
    lappend rows [list "工作表" [join [lmap s $sheets {dict get $s name}] "、"]]
    lappend rows [list "來源" "直接讀取 Capture 設計（PinList $::pinlist::version，只讀）。網路、腳位、電阻與阻值都是設計中的事實。"]
    lappend rows [list "外拉判定" "已裝電阻 >100Ω 且另一端是電源符號或 GND 網路（或經已裝 ≤100Ω 電阻／磁珠到達電源，標「供電經」）：列為 PU／PD。同一點同時有 PU 與 PD 時標「分壓」。≤100Ω 的已裝電阻、磁珠、電感與兩端都是訊號的電容視為串接元件，會沿著它繼續追查（最多 4 層）。"]
    lappend rows [list "NL 判定" "零件 Value 以 NL／DNP／DNI 開頭或含「NL/」視為未裝，只列為選配。"]
    lappend rows [list "端點" "列出網路上非電阻、電容、電感的零件腳；不穿越主動元件。"]
    lappend rows [list "空白欄位" "I/O 方向、預設電位、EC 設定、功能說明等需 FW 或設計者判斷，工具不填。"]
    lappend rows [list "連接器判定" "料號符合 site_config.tcl 的 connector_pn，或沒有料號且 RefDes 以 CN／J／CON／JP／P 開頭。"]
    set sheets [linsert $sheets 0 [dict create name "Note" headers {"項目" "內容"} widths {18 110} rows $rows freeze A2 wrapCols {1}]]
    write_xlsx $path $sheets
    set n 0
    foreach s $sheets { incr n [llength [dict get $s rows]] }
    log "wrote $path ([llength $sheets] sheets)"
    return "已匯出 [llength $sheets] 張工作表、$n 列：[file nativename $path]"
}

# ------------------------------------------------------------------ dialog

proc ::pinlist::show {args} {
    if {[catch {package require Tk 8.6} e]} { log "Tk is not available: $e"; return }
    update
    catch {wm withdraw .}
    set w .pinlist
    if {[winfo exists $w]} { front; return }
    toplevel $w
    wm title $w "GPIO／Connector List 匯出 $::pinlist::version"
    catch {wm attributes $w -toolwindow 1}
    set f [ttk::frame $w.f -padding 10]
    pack $f -fill both -expand 1
    ttk::label $f.design -text "" -font {TkDefaultFont 10 bold}
    grid $f.design -row 0 -column 0 -columnspan 3 -sticky w
    ttk::button $f.load -text "讀取設計" -command ::pinlist::load
    grid $f.load -row 0 -column 3 -sticky e

    ttk::labelframe $f.c -text "晶片（GPIO Table）" -padding 6
    listbox $f.c.lb -selectmode extended -height 18 -width 46 -exportselection 0 -font {TkFixedFont 9}
    ttk::scrollbar $f.c.sb -command [list $f.c.lb yview]
    $f.c.lb configure -yscrollcommand [list $f.c.sb set]
    ttk::checkbutton $f.c.only -text "只列 GPIO 腳（不勾則列出全部腳位）" -variable ::pinlist::gpioOnly
    ttk::button $f.c.auto -text "選有 GPIO 的晶片" -command {::pinlist::select_gpio}
    ttk::button $f.c.none -text "全不選" -command {.pinlist.f.c.lb selection clear 0 end}
    grid $f.c.lb $f.c.sb -sticky nsew
    grid $f.c.only -columnspan 2 -sticky w -pady {4 0}
    grid $f.c.auto -columnspan 2 -sticky w -pady {4 0}
    grid $f.c.none -columnspan 2 -sticky w -pady {4 0}
    grid rowconfigure $f.c 0 -weight 1
    grid columnconfigure $f.c 0 -weight 1

    ttk::labelframe $f.k -text "連接器（Connector List）" -padding 6
    listbox $f.k.lb -selectmode extended -height 18 -width 46 -exportselection 0 -font {TkFixedFont 9}
    ttk::scrollbar $f.k.sb -command [list $f.k.lb yview]
    $f.k.lb configure -yscrollcommand [list $f.k.sb set]
    ttk::button $f.k.all -text "全選" -command {.pinlist.f.k.lb selection set 0 end}
    ttk::button $f.k.none -text "全不選" -command {.pinlist.f.k.lb selection clear 0 end}
    grid $f.k.lb $f.k.sb -sticky nsew
    grid $f.k.all -columnspan 2 -sticky w -pady {4 0}
    grid $f.k.none -columnspan 2 -sticky w -pady {4 0}
    grid rowconfigure $f.k 0 -weight 1
    grid columnconfigure $f.k 0 -weight 1

    grid $f.c -row 1 -column 0 -columnspan 2 -sticky nsew -pady 6 -padx {0 6}
    grid $f.k -row 1 -column 2 -columnspan 2 -sticky nsew -pady 6

    ttk::frame $f.b
    ttk::label $f.b.l -text "板名（GPIO 表的 Net Name 欄標題）："
    ttk::entry $f.b.e -width 20 -textvariable ::pinlist::board
    pack $f.b.l $f.b.e -side left
    grid $f.b -row 2 -column 0 -columnspan 4 -sticky w

    ttk::frame $f.btn
    ttk::button $f.btn.go -text "匯出 Excel…" -command ::pinlist::run
    ttk::button $f.btn.close -text "關閉" -command [list destroy $w]
    ttk::label $f.btn.status -text ""
    pack $f.btn.go -side left
    pack $f.btn.status -side left -padx 8
    pack $f.btn.close -side right
    grid $f.btn -row 3 -column 0 -columnspan 4 -sticky ew -pady {8 0}
    grid columnconfigure $f {0 2} -weight 1
    grid rowconfigure $f 1 -weight 1
    update idletasks
    wm minsize $w 760 520
    wm geometry $w 980x640
    front
    load
}

proc ::pinlist::front {} {
    set w .pinlist
    catch {wm deiconify $w; raise $w; wm attributes $w -topmost 1; focus -force $w}
    after 300 [list catch [list wm attributes $w -topmost 0]]
}

proc ::pinlist::status {msg} {
    if {[winfo exists .pinlist.f.btn.status]} { .pinlist.f.btn.status configure -text $msg; update }
}

proc ::pinlist::load {} {
    variable chipList; variable connList; variable design; variable board
    set f .pinlist.f
    . configure -cursor watch
    if {[catch {read_design ::pinlist::status} e]} {
        . configure -cursor ""
        status ""
        $f.design configure -text $e
        return
    }
    . configure -cursor ""
    set chipList [chips]
    set connList [connectors]
    $f.c.lb delete 0 end
    foreach c $chipList {
        lassign $c ref value np ng
        $f.c.lb insert end [format "%-14s %-18s %4d 腳 %s" $ref [string range $value 0 17] $np [expr {$ng ? "GPIO $ng" : ""}]]
    }
    $f.k.lb delete 0 end
    variable parts
    foreach r $connList {
        $f.k.lb insert end [format "%-16s %-16s %3d 腳%s" $r [string range [dict get $parts($r) value] 0 15] [npins $r] [expr {[loaded $r] ? "" : " NL"}]]
    }
    if {$board eq ""} { set board [regsub {[-_]A\d+$} [file rootname [file tail $design]] ""] }
    $f.design configure -text "設計：[file tail $design]　晶片 [llength $chipList] 顆、連接器 [llength $connList] 個"
    select_gpio
    $f.k.lb selection set 0 end
    status ""
}

proc ::pinlist::select_gpio {} {
    variable chipList
    set lb .pinlist.f.c.lb
    $lb selection clear 0 end
    set i 0
    foreach c $chipList { if {[lindex $c 3] > 0} { $lb selection set $i }; incr i }
}

proc ::pinlist::run {} {
    variable chipList; variable connList; variable design; variable gpioOnly; variable board
    set f .pinlist.f
    set refs {}
    foreach i [$f.c.lb curselection] { lappend refs [lindex $chipList $i 0] }
    set conns {}
    foreach i [$f.k.lb curselection] { lappend conns [lindex $connList $i] }
    if {![llength $refs] && ![llength $conns]} {
        tk_messageBox -parent .pinlist -icon warning -title "匯出" -message "請至少選一顆晶片或一個連接器"
        return
    }
    set name "[file rootname [file tail $design]]_PinList_[clock format [clock seconds] -format %Y%m%d_%H%M].xlsx"
    set path [tk_getSaveFile -parent .pinlist -title "匯出 Excel" -initialdir [file dirname $design] -initialfile $name \
        -defaultextension .xlsx -filetypes {{Excel {.xlsx}}}]
    if {$path eq ""} return
    . configure -cursor watch
    status "產生中…"
    set err [catch {export $path $refs $conns $gpioOnly $board} msg]
    . configure -cursor ""
    if {$err} {
        status ""
        tk_messageBox -parent .pinlist -icon error -title "匯出" -message "沒有完成：$msg"
        log "failed: $msg"
        return
    }
    status $msg
}

# ------------------------------------------------------------------ menu

proc ::pinlist::true {args} { return true }
proc ::pinlist::enabled {args} {
    if {[catch {GetActivePMDesign} d] || $d eq "" || $d eq "NULL"} { return false }
    return true
}

proc ::pinlist::install_menu {} {
    catch {UnregisterAction "PinListAction"}
    catch {UnregisterAction "PinListUpdate"}
    RegisterAction "PinListAction" "::pinlist::true" "" "::pinlist::show" ""
    RegisterAction "PinListUpdate" "::pinlist::true" "" "::pinlist::enabled" ""
    catch {
        InsertXMLMenu [list [list "Tools" "PinListMenu"] "" "" [list "action" "&Pin List Export..." "0" "PinListAction" "PinListUpdate" "" "" "" "Export GPIO table and connector list to Excel"] ""]
    }
}

# loaded by the Claude engine (captools.tcl): no menus
if {![info exists ::capturemate_nomenu]} { ::pinlist::install_menu }
