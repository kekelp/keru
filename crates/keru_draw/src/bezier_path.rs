type V = [f32; 2];

pub(crate) const NO_CUT: [f32; 2] = [0.0, f32::MAX];

pub(crate) struct PathPiece {
    pub curve: [V; 3],
    /// `[start_angle, start_offset, end_angle, end_offset]`, in local (pre-transform) space.
    pub cuts: [f32; 4],
}

struct Sub {
    curve: [V; 3],
    t0: f32,
    t1: f32,
    cuts: [f32; 4],
}

pub(crate) const NO_CUTS: [f32; 4] = [NO_CUT[0], NO_CUT[1], NO_CUT[0], NO_CUT[1]];

// The maximum angle that a piece can turn. It must be less than 90°, so that the piece stays on its side of the cuts at its ends.
const MAX_TURN: f32 = 75.0 * std::f32::consts::PI / 180.0;

// At a corner sharper than this, the two curves can't be separated with a straight cut, so the overlap stays.
const MIN_CORNER_COS: f32 = -0.866; // cos(150°)

fn eval(c: &[V; 3], t: f32) -> V {
    let u = 1.0 - t;
    let a = u * u;
    let b = 2.0 * u * t;
    let d = t * t;
    [a * c[0][0] + b * c[1][0] + d * c[2][0], a * c[0][1] + b * c[1][1] + d * c[2][1]]
}

fn deriv(c: &[V; 3], t: f32) -> V {
    let u = 1.0 - t;
    [
        2.0 * (u * (c[1][0] - c[0][0]) + t * (c[2][0] - c[1][0])),
        2.0 * (u * (c[1][1] - c[0][1]) + t * (c[2][1] - c[1][1])),
    ]
}

fn sub(a: V, b: V) -> V {
    [a[0] - b[0], a[1] - b[1]]
}

fn dot(a: V, b: V) -> f32 {
    a[0] * b[0] + a[1] * b[1]
}

fn cross(a: V, b: V) -> f32 {
    a[0] * b[1] - a[1] * b[0]
}

fn len(v: V) -> f32 {
    dot(v, v).sqrt()
}

fn normalize(v: V) -> V {
    let l = len(v).max(1e-12);
    [v[0] / l, v[1] / l]
}

// The tangent direction at `t`. If the derivative is zero (control point on an end point), use the chord.
fn tangent(c: &[V; 3], t: f32) -> V {
    let mut d = deriv(c, t);
    if len(d) < 1e-6 {
        d = sub(c[2], c[0]);
    }
    normalize(d)
}

// The part of the curve between parameters `a` and `b`.
fn sub_curve(c: &[V; 3], a: f32, b: f32) -> [V; 3] {
    let p0 = eval(c, a);
    let d = deriv(c, a);
    let h = (b - a) * 0.5;
    [p0, [p0[0] + d[0] * h, p0[1] + d[1] * h], eval(c, b)]
}

// Push the parts of the curve, split so that each part turns at most MAX_TURN.
fn push_split_curve(subs: &mut Vec<Sub>, curve: [V; 3]) {
    // The derivative moves linearly from `a` to `b`, so the tangent turns monotonically.
    let a = sub(curve[1], curve[0]);
    let b = sub(curve[2], curve[1]);
    let mut t0 = 0.0;
    if len(a) > 1e-6 && len(b) > 1e-6 {
        let turn = cross(a, b).atan2(dot(a, b));
        let parts = (turn.abs() / MAX_TURN).ceil().max(1.0) as usize;
        let a_angle = a[1].atan2(a[0]);
        for k in 1..parts {
            // The parameter where the tangent has turned by a fraction k / parts of the total turn.
            let phi = a_angle + turn * k as f32 / parts as f32;
            let d = [phi.cos(), phi.sin()];
            let t = cross(a, d) / (cross(a, d) - cross(b, d));
            subs.push(Sub { curve, t0, t1: t, cuts: NO_CUTS });
            t0 = t;
        }
    }
    subs.push(Sub { curve, t0, t1: 1.0, cuts: NO_CUTS });
}

pub(crate) fn split_path(start: V, segments: &[[V; 2]]) -> Vec<PathPiece> {
    let mut subs: Vec<Sub> = Vec::new();
    let mut prev = start;
    for &[control, end] in segments {
        let curve = [prev, control, end];
        prev = end;
        if len(sub(end, curve[0])) < 1e-4 && len(sub(control, curve[0])) < 1e-4 {
            continue;
        }
        push_split_curve(&mut subs, curve);
    }

    let n = subs.len();
    if n == 0 {
        return Vec::new();
    }
    let closed = n >= 2 && len(sub(prev, start)) < 1e-3;
    let joint_count = if closed { n } else { n - 1 };

    for i in 0..joint_count {
        let j = (i + 1) % n;
        let ta = tangent(&subs[i].curve, subs[i].t1);
        let tb = tangent(&subs[j].curve, subs[j].t0);
        if dot(ta, tb) < MIN_CORNER_COS {
            continue;
        }
        let q = eval(&subs[j].curve, subs[j].t0);
        let normal = normalize([ta[0] + tb[0], ta[1] + tb[1]]);
        let offset = dot(q, normal);

        // The curve before the joint keeps the side behind the cut, the curve after the joint keeps the side in front of it.
        subs[i].cuts[2] = normal[1].atan2(normal[0]);
        subs[i].cuts[3] = offset;
        subs[j].cuts[0] = (-normal[1]).atan2(-normal[0]);
        subs[j].cuts[1] = -offset;
    }

    subs.iter().map(|s| PathPiece { curve: sub_curve(&s.curve, s.t0, s.t1), cuts: s.cuts }).collect()
}
