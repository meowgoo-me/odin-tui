package tui

import "core:fmt"
import px "core:sys/posix"
import lx "core:sys/linux"

import "core:os"
import "core:io"

import "core:math"
import "core:slice"

import "core:log"


// NOTE: data is sequential rows
Buffer :: struct($Item : typeid) {
    size : Size,
    data : []Item,
}

buffer_create :: proc (size : Size, $ty : typeid, allocator := context.allocator) -> (buffer : Buffer(ty), ok : bool = false) {
    buffer = Buffer(ty){ size = size, data = make([]ty, size.x * size.y, allocator) }
    ok = true
    return
}

buffer_free :: proc (buffer : Buffer($ty)) {
    delete(buffer.data)
}

buffer_get :: proc (buffer : Buffer($ty), pos : Pos) -> (cell : ty, ok : bool = false) {
    if pos.x < 0 || pos.y < 0 { return }
    if pos.x >= buffer.size.x || pos.y >= buffer.size.y { return }

    index := pos.y * buffer.size.x + pos.x
    if index < 0 || cast(int)index >= len(buffer.data) { return }
    return buffer.data[index], true
}

buffer_set :: proc (buffer : Buffer($ty), pos : Pos, value : ty) -> (ok : bool = false) {
    if pos.x < 0 || pos.y < 0 { return }
    if pos.x >= buffer.size.x || pos.y >= buffer.size.y { return }
    index := pos.y * buffer.size.x + pos.x
    if index < 0 || cast(int)index >= len(buffer.data) { return }
    buffer.data[index] = value
    ok = true
    return
}

buffer_reset :: proc (buffer : Buffer($ty), value : ty) {
    for i in 0..<(buffer.size.x * buffer.size.y) {
        buffer.data[i] = value
    }
}

buffer_copyToBuffer :: proc (dst : Buffer($ty), src : Buffer(ty), offset : Pos = { 0, 0 }) {
    for x in 0..<src.rect.z {
        for y in 0..<src.rect.w {
            buffer_set(dst, { x, y } + src.rect.xy + offset, buffer_get(src, { x, y }) or_continue)
        }
    }
}

// TODO: should we remove any .None from box?
drawBoxCell :: proc (buffer : Buffer(BoxCellData), pos : Pos, box : BoxCellData) {
    v, _ := buffer_get(buffer, pos)
    buffer_set(buffer, pos, BoxCellData{ v.masks | box.masks, box.style })
}

drawBox :: proc (buffer : Buffer(BoxCellData), rect : Rect, box : BoxType, style : FontStyle) {
    if box == .None { return }
    br := br_from_rect(rect)

    for x in (rect.x + 1)..<(br.x - 1) {
        drawBoxCell(buffer, Pos{ x,   rect.y }, BoxCellData{ { {}, { box }, {}, { box } }, style })
        drawBoxCell(buffer, Pos{ x, br.y - 1 }, BoxCellData{ { {}, { box }, {}, { box } }, style })
    }

    for y in (rect.y + 1)..<(br.y - 1) {
        drawBoxCell(buffer, Pos{ rect.x,   y }, BoxCellData{ { { box }, {}, { box }, {} }, style })
        drawBoxCell(buffer, Pos{ br.x - 1, y }, BoxCellData{ { { box }, {}, { box }, {} }, style })
    }

    // tl tr br bl
    drawBoxCell(buffer, Pos{ rect.x,   rect.y   }, BoxCellData{ { {},      { box }, { box }, {}      }, style })
    drawBoxCell(buffer, Pos{ br.x - 1, rect.y   }, BoxCellData{ { {},      {},      { box }, { box } }, style })
    drawBoxCell(buffer, Pos{ br.x - 1, br.y - 1 }, BoxCellData{ { { box }, {},      {},      { box } }, style })
    drawBoxCell(buffer, Pos{ rect.x,   br.y - 1 }, BoxCellData{ { { box }, { box }, {},      {}      }, style })
}

drawLine :: proc (buffer : Buffer(BoxCellData), rect : Rect, box : BoxType, style : FontStyle) {
    if box == .None { return }
    if rect.z != 1 && rect.w != 1 { return }
    
    mask : [4]BoxTypeMask = rect.z == 1 ? { { box }, {}, { box }, {} } : { {}, { box }, {}, { box } }

    br := br_from_rect(rect)
    for y in (rect.y)..<(br.y) {
        for x in (rect.x)..<(br.x) {
            drawBoxCell(buffer, { x, y }, BoxCellData{ mask, style })
        }
    }

    // NOTE: ehhhh idk this is kinda jank but it works for reasonable cases
    if rect.z == 1 {
        drawBoxCell(buffer, { rect.x, rect.y - 1 }, BoxCellData{ { {}, {}, { box }, {} }, style })
        drawBoxCell(buffer, { rect.x, br.y },       BoxCellData{ { { box }, {}, {}, {} }, style })
    }
    else {
        drawBoxCell(buffer, { rect.x - 1, rect.y }, BoxCellData{ { {}, { box }, {}, {} }, style })
        drawBoxCell(buffer, { br.x,       rect.y }, BoxCellData{ { {}, {}, {}, { box } }, style })
    }
}

cc_resolveBoxBuffer :: proc (cb : ^CommandBuffer, buffer : Buffer(BoxCellData)) {
    for y in 0..<buffer.size.y {
        consecutive := false

        for x in 0..<buffer.size.x {
            box := buffer_get(buffer, { x, y }) or_continue
            if box.masks == {} {
                consecutive = false
                continue
            }


            candidate : BoxCharacter
            foundCandidate : bool = false
            for c in BoxCharacters {
                if (box.masks[0] & c.masks[0] == {} && box.masks[0] | c.masks[0] != {}) ||
                   (box.masks[1] & c.masks[1] == {} && box.masks[1] | c.masks[1] != {}) ||
                   (box.masks[2] & c.masks[2] == {} && box.masks[2] | c.masks[2] != {}) ||
                   (box.masks[3] & c.masks[3] == {} && box.masks[3] | c.masks[3] != {}) { continue }

                candidate = c
                foundCandidate = true
                break
            }

            if !foundCandidate {
                candidate.character = '#'
            }

            if !consecutive {
                consecutive = true
                c_goto(cb, { x, y })
            }
            c_style(cb, box.style)
            c_appendRune(cb, candidate.character)
        }
    }
}





applyStretching :: proc (total : u64, stretchings : []Stretching, values : []u64) {
    sum : u64 = 0
    for v in values { sum += v }

    delta : i64 = (i64(total) - i64(sum))
    deltaOriginal := delta

    one : f64 = 0
    for s in stretchings { one += cast(f64)calculatePriority(s) }

    for &v, i in values {
        p := cast(f64)calculatePriority(stretchings[i])
        inc := cast(i64)math.round(f64(deltaOriginal) * (p / one))

        if i64(v) + inc < 0 {
            inc -= (i64(v) + inc)
            log.debugf("COMPOEN")
        }

        delta -= inc
        v = u64(i64(v) + inc)
    }

    if delta == 0 { return }

    // for &v, i in values {
    //     s := stretchings[i]
    //     if s.fill == .Expand {
    //         p := cast(f64)calculatePriority(s)
    //         inc := i64(f64(delta) * (p / one))
    //
    //         if i64(v) + inc < 0 {
    //             inc -= (i64(v) + inc)
    //         }
    //
    //         delta -= inc
    //         v = u64(i64(v) + inc)
    //     }
    // }
    //
    // if delta == 0 { return }
}


TerminalState :: struct {
    termios : px.termios,
}

interactiveEnable :: proc () -> (state : TerminalState, ok : bool = false) {
    if px.tcgetattr(px.STDIN_FILENO, &state.termios) != .OK { return }

    term := state.termios
    // NOTE: https://man7.org/linux/man-pages/man3/cfmakeraw.3.html
    // TODO: not sure if we want to disable INLCR/ICRNL
    term.c_iflag -= { .IGNBRK, .BRKINT, .PARMRK, .ISTRIP, /*.INLCR,*/ .IGNCR, /*.ICRNL,*/ .IXON }
    term.c_oflag -= { .OPOST }
    term.c_lflag -= { .ECHO, .ECHONL, .ICANON, .ISIG, .IEXTEN }
    term.c_cflag -= (px.CSIZE + { .PARENB })
    term.c_cflag += { .CS8 }

    if px.tcsetattr(px.STDIN_FILENO, .TCSANOW, &term) != .OK { panic("billions must die") }

    // Disable cursor
    os.write_string(os.stdout, "\e[?25l")
    // Enable alternative buffer
    os.write_string(os.stdout, "\e[?1049h")

    return
}

interactiveDisable :: proc (state : TerminalState) {
    state := state
    px.tcsetattr(px.STDIN_FILENO, .TCSANOW, &state.termios)

    // Disable alternative buffer
    os.write_string(os.stdout, "\e[?1049l")
    // Enable cursor
    os.write_string(os.stdout, "\e[?25h")
}



RenderingContext :: struct {
    screenRect : Rect,
    commandBuffer : ^CommandBuffer,

    bufferBoxes : Buffer(BoxCellData),
}
