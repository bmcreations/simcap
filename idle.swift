// IdleShot and idleAction decide what the simulator's idle floor (main.swift)
// does on each tick. A static screen composites nothing, so the floor is what
// gets a frame out at startup and keeps one coming on a screen nobody touches.
// Re-encoding every time the floor elapsed came to a frame every 500ms of an
// unchanged picture, since the floor is checked on a 250ms tick against an
// encode stamped just after the last one. An unchanged surface is now
// re-encoded only for a refresh about once a second and when the keyframe
// interval falls due, which it forces, so the keyframe stays on time with no
// composite to carry it. Times are uptime nanoseconds.

// IdleShot is what says the framebuffer has not changed since the last
// encode: the same surface, its seed (which IOSurface bumps on every write)
// unmoved, and the same turn.
struct IdleShot: Equatable {
    let id: UInt32
    let seed: UInt32
    let turn: Int
}

enum IdleAction: Equatable {
    case skip
    case encode
    case key // encode, and force it to be a keyframe
}

// idleAction is one tick's decision. sinceEncode is the time since the main
// encoder's last frame, sinceKey since its last keyframe. A period counts as
// reached on the tick nearest to it (half a tick early), because encodes are
// stamped a little after the tick that asked for them: with a whole tick of
// lateness allowed, a 1s refresh on a 250ms tick would land every 1.25s.
// keyPending is a keyframe asked for and not yet sent; fast is a foldable's
// panel-lighting window, where every floor encodes as it did before.
func idleAction(sinceEncode: UInt64, sinceKey: UInt64, tick: UInt64, floor: UInt64, refresh: UInt64,
                keyInterval: UInt64, keyPending: Bool, fast: Bool, last: IdleShot?, now: IdleShot?) -> IdleAction {
    if sinceEncode < floor { return .skip }
    if keyPending || fast { return .encode }
    guard let last, let now, last == now else { return .encode }
    let slack = tick / 2
    if sinceKey + slack >= keyInterval { return .key }
    if sinceEncode + slack >= refresh { return .encode }
    return .skip
}
