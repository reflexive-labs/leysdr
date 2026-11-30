// SPDX-License-Identifier: Apache-2.0

// The waterfall's shader, as source compiled at launch. `swift build` does not compile a
// `.metal` resource into a library the way Xcode does, and a shader that silently fails to load
// leaves a dark panel with no error; compiling from source works under both builds and fails with a
// compiler message that the window can show.
//
// One byte a bin in a ring texture, newest row at the top, one row per pixel, coloured through
// the six-stop ramp between the row's own cold end and that + range. Each ring slot has four
// numbers beside it (`WaterfallBuffer.slotTerms`): where its bins land across the view, so a row
// is drawn at the frequency it was captured at and the pixels it does not reach are the ground,
// its cold end, which is its level epoch's and never the newest row's, and whether it is drawn at
// all (a row just after a retune is a gap). A pixel column that covers several bins takes the
// loudest, so a carrier one bin wide is never lost between two pixels. A row captured while the
// radio clipped has its first two pixels in `recording`, from a byte a ring slot beside the
// uniforms. What a recording kept is not the shader's: the time gutter beside the waterfall draws it in SwiftUI. The
// uniforms are scalars only and `WaterfallUniforms` in WaterfallView.swift lists the same fields in
// the same order: change both together.

enum WaterfallShader {
    static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            uint head;          // ring slot of the newest row
            uint rowsWritten;   // rows in the ring, at most capacity
            uint capacity;
            uint bins;
            float rangeU8;      // how far above a row's cold end the ramp reaches, in DB_U8 units
            float width;        // drawable size, pixels
            float height;
            float rowsPerPixel;
            float markR;        // `recording`, a clipped row's mark
            float markG;
            float markB;
        };

        struct VertexOut {
            float4 position [[position]];
        };

        vertex VertexOut waterfall_vertex(uint vid [[vertex_id]]) {
            // One triangle that covers the drawable.
            const float2 corners[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
            VertexOut out;
            out.position = float4(corners[vid], 0.0, 1.0);
            return out;
        }

        static float3 ramp(float frac, constant float4 *stops) {
            float x = clamp(frac, 0.0, 1.0) * 5.0;
            uint i = min(uint(x), 4u);
            float t = x - float(i);
            return mix(stops[i].rgb, stops[i + 1].rgb, t);
        }

        fragment float4 waterfall_fragment(VertexOut in [[stage_in]],
                                           texture2d<uint, access::read> rows [[texture(0)]],
                                           constant Uniforms &u [[buffer(0)]],
                                           constant float4 *stops [[buffer(1)]],
                                           constant uchar *clipped [[buffer(2)]],
                                           constant float4 *terms [[buffer(3)]]) {
            const float3 ground = float3(0x0B / 255.0, 0x0D / 255.0, 0x0F / 255.0);
            // Age in rows: y = 0 is the newest row. Past what has been written there is nothing yet.
            uint age = uint(in.position.y * u.rowsPerPixel);
            if (age >= u.rowsWritten || u.bins == 0) {
                return float4(ground, 1.0);
            }
            uint slot = (u.head + u.capacity - age) % u.capacity;
            // A row captured while the radio clipped: its first two pixels are the mark.
            // `position` is in drawable pixels, centres at 0.5 and 1.5.
            if (in.position.x < 2.0 && clipped[slot] != 0) {
                return float4(u.markR, u.markG, u.markB, 1.0);
            }
            // The row's terms: bin = offset + scale * x across the view, its cold end, drawn.
            float4 t = terms[slot];
            if (t.w == 0.0) {
                return float4(ground, 1.0);
            }
            // The bins under this pixel column: the loudest wins. A column the row does not
            // reach, because it was captured elsewhere, is the ground.
            float x0 = floor(in.position.x) / u.width;
            float x1 = (floor(in.position.x) + 1.0) / u.width;
            float b0f = t.x + t.y * x0;
            float b1f = t.x + t.y * x1;
            if (b1f <= 0.0 || b0f >= float(u.bins)) {
                return float4(ground, 1.0);
            }
            uint b0 = uint(max(b0f, 0.0));
            uint b1 = max(b0, uint(min(b1f, float(u.bins - 1))));
            // The cap bounds the loop's work per pixel, so a wrong uniform cannot make one pixel
            // scan the whole row; 64 is more bins than a column covers at any width the panel gets
            // (2048 bins over a drawable 32 pixels wide), and 16 under-reported a peak the spectrum
            // showed when the window was narrow.
            uint hi = min(b1, b0 + 64u);
            uint loudest = 0;
            for (uint b = b0; b <= hi; b++) {
                loudest = max(loudest, rows.read(uint2(b, slot)).r);
            }
            float frac = (float(loudest) - t.z) / max(u.rangeU8, 1.0);
            return float4(ramp(frac, stops), 1.0);
        }
        """
}
