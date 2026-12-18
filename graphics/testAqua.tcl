# echo 'source graphics/testAqua.tcl' | magic -noconsole -T scmos -rcfile /dev/null
proc checkAqua {} {
    if {[tk windowingsystem] ne "aqua" || [display] ne "AQUA"} {
        error "expected the native Tk Aqua driver"
    }
    set w [windownames layout]
    if {[llength $w] != 1 || [winfo toplevel $w] eq $w} {error "missing Tk wrapper"}
    foreach key {Button1 XK_Up XK_F5} {
        if {[macro list $key] eq {}} {error "missing default binding: $key"}
    }
    magic::box values 5 10 41 30
    update
    set swatch [winfo parent $w].toolbar.canvas.frame.fmetal1.b
    set right [expr {$::tk_version < 9 ? 2 : 3}]
    set middle [expr {$::tk_version < 9 ? 3 : 2}]
    event generate $swatch <ButtonPress-$right>
    event generate $swatch <ButtonPress-1>
    magic::select area m1
    if {[lindex [magic::what -list] 0] ne {}} {error "right-click painted metal1"}
    event generate $swatch <ButtonPress-$middle>
    magic::label test center m1
    magic::select area m1
    if {[lindex [magic::what -list] 0] ne "metal1"} {error "paint failed"}
    view
    focus -force $w
    update
    foreach {key expected} {r {5 10 25 46} R {5 10 41 30}} {
        event generate $w <KeyPress-$key> -x 85 -y 40
        update
        if {[magic::box values] ne $expected} {error "rotation failed: $key"}
    }
    magic::select clear
    # Exercise cached outlines with holes and a descender across zooms.
    magic::label B8gQ FreeSans 6 35 0 0 center m1
    # Reuse a populated view, then invalidate it while zoomed in.
    view; update
    set initialView [view get]
    zoom .5; update
    if {[view get] eq $initialView} {error "zoom failed"}
    magic::paint m2; update
    magic::undo; update
    see no m1; update
    see m1; update
    zoom 2; update
    redraw; update
    magic::select area
    if {[lindex [magic::what -list] 0] ne "metal1"} {error "unexpected paint after undo"}
    magic::select clear
    foreach {key expected} {Control-space wiring Shift-space box} {
        event generate $w <$key> -x 85 -y 40
        update
        if {[magic::tool type] ne $expected} {error "tool switch failed: $key"}
    }

    focus -force $w
    update
    set pointer [winfo pointerxy $w]
    lassign $pointer x y
    set pos [$w cursor window]
    if {$pointer eq [winfo pointerxy $w] &&
        $pos ne [list [expr {$x - [winfo rootx $w]}] [expr {[winfo height $w] + [winfo rooty $w] - $y}]]} {
        error "wrong layout cursor position: $pos"
    }
    if {[package vcompare [package present Tk] 9.0] >= 0} {
        set ::hits {}
        foreach {key action} {
            XK_Pointer_Button4 up XK_Pointer_Button5 down
            Shift_XK_Pointer_Button4 left Shift_XK_Pointer_Button5 right
            Control_XK_Pointer_Button4 zoom
        } {
            macro $key [list lappend ::hits $action]
        }
        foreach {event delta} {
            TouchpadScroll 15 TouchpadScroll 25 TouchpadScroll 65496
            TouchpadScroll 2621440 TouchpadScroll -2621440
            Control-TouchpadScroll 40
        } {
            event generate $w <$event> -delta $delta -x 85 -y 40
            update
        }
        if {$::hits ne {up down left right zoom}} {error "trackpad: $::hits"}
    }
    foreach key {Control_XK_s Control_XK_3 XK_3 Control_XK_q Control_XK_1} {
        macro $key [list set ::hit $key]
    }
    foreach {event expected} {
        Control-KeyPress-3 Control_XK_3 Control-KeyPress-s Control_XK_s
        KeyPress-3 XK_3 Control-KeyPress-1 Control_XK_1 Control-KeyPress-q Control_XK_q
    } {
        set ::hit {}
        event generate $w <$event> -x 85 -y 40
        update
        if {$::hit ne $expected} {error "$event: expected $expected, got $::hit"}
    }
    foreach {event key args} {
        KeyPress-Tab Control_XK_i {}
        KeyPress-Return XK_Return {}
        KeyPress-BackSpace XK_BackSpace {}
        KeyPress-Escape XK_Escape {}
        KeyPress-Delete XK_Delete {}
        Mod3-Mod4-Up XK_Up {}
        Mod4-F5 XK_F5 {}
        KeyPress-a a {}
        ButtonPress-1 Button1 {}
        ButtonPress-2 Button2 {}
        ButtonPress-3 Button3 {}
        MouseWheel XK_Pointer_Button4 {-delta 1}
        MouseWheel XK_Pointer_Button5 {-delta -1}
    } {
        if {[package vcompare [package present Tk] 9.0] < 0} {
            set key [string map {Button2 Button3 Button3 Button2} $key]
        }
        set ::hit {}
        macro $key [list set ::hit [list $key %W]]
        event generate $w <$event> -x 85 -y 40 {*}$args
        update
        if {$::hit ne [list $key $w]} {error "$event: expected $key on $w, got $::hit"}
    }

    # Exercise presentation while Tk exposes a second native window.
    wm geometry [winfo toplevel $w] 940x600
    update
    $w scroll u .1 w
    openwindow
    update
    set wins [windownames layout]
    if {[llength $wins] != 2} {error "second layout window did not open"}
    foreach other $wins {
        if {$other ne $w} {closewindow $other}
    }
    update
    if {[windownames layout] ne $w} {error "wrong layout window closed"}
}
if {[catch checkAqua]} {
    puts stderr $::errorInfo
    quit 1 -noprompt
}
puts "PASS: Aqua"
quit -noprompt
