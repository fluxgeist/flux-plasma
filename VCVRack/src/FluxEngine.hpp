// Flux Plasma engine: three-loop feedback mixer.
// Straight C++ port of MaxForLive/FluxPlasma.genexpr (itself a port of Shared/KleinDSP.swift),
// with no Rack dependencies so it can be tested on its own.
// Signals are in "full scale" units: 1.0 = 0 dBFS (the module converts to and from 5 V).
#pragma once
#include <cmath>
#include <cstdint>
#include <vector>
#include <algorithm>

namespace flux {

static const float kPi = 3.14159265358979f;

// Knob curves, identical to the app (every knob is 0...1)
inline float gainMap(float v) { return 2.f * v * v; }                 // 0.707 = unity, max +6 dB
inline float fbMap(float v) { return 1.5f * v * v; }                  // up to 1.5x: self-oscillation
inline float makeupMap(float v) { return std::pow(4.f, 2.f * v - 1.f); }  // -12 ... +12 dB
inline float hpfHz(float v) { return 20.f * std::pow(200.f, v); }
inline float lpfHz(float v) { return 200.f * std::pow(100.f, v); }
inline float phaseHz(float v) { return 20000.f * std::pow(0.0025f, v); }

inline float softclip(float x) {
	if (x > 3.f) return 1.f;
	if (x < -3.f) return -1.f;
	float x2 = x * x;
	return x * (27.f + x2) / (27.f + 9.f * x2);
}

// Channel clipper: clean to 0.7, then rounds off into a ceiling of 1
inline float chclip(float x) {
	float a = std::fabs(x);
	if (a <= 0.7f) return x;
	float y = 0.7f + 0.3f * std::tanh((a - 0.7f) / 0.3f);
	return x < 0.f ? -y : y;
}

inline bool bad(float x) { return !(std::fabs(x) < 1e30f); }  // NaN or inf, safe under fast-math

struct Coefs { float b0 = 0, b1 = 0, b2 = 0, a1 = 0, a2 = 0; };

// 12 dB/oct biquad, Q = 0.707
inline Coefs biquad(float f, bool high, float sr) {
	float w = 2.f * kPi * f / sr;
	float c = std::cos(w), s = std::sin(w);
	float al = s / (2.f * 0.70710678f);
	float a0 = 1.f + al;
	Coefs k;
	k.b0 = high ? (1.f + c) / 2.f / a0 : (1.f - c) / 2.f / a0;
	k.b1 = high ? -(1.f + c) / a0 : (1.f - c) / a0;
	k.b2 = k.b0;
	k.a1 = -2.f * c / a0;
	k.a2 = (1.f - al) / a0;
	return k;
}

// HPF then LPF, 6 dB (one-pole) or 12 dB (biquad)
struct SendFilter {
	float s0 = 0, s1 = 0, s2 = 0, s3 = 0, s4 = 0, s5 = 0;
	void reset() { s0 = s1 = s2 = s3 = s4 = s5 = 0; }
	float process(float v, const Coefs& h, const Coefs& l, float hk, float lk, bool steep, bool useH, bool useL) {
		float y = v;
		if (useH) {
			if (steep) {
				float o = h.b0 * y + s0;
				s0 = h.b1 * y - h.a1 * o + s1;
				s1 = h.b2 * y - h.a2 * o;
				y = o;
			} else {
				s4 += hk * (y - s4);
				y = y - s4;
			}
		}
		if (useL) {
			if (steep) {
				float o = l.b0 * y + s2;
				s2 = l.b1 * y - l.a1 * o + s3;
				s3 = l.b2 * y - l.a2 * o;
				y = o;
			} else {
				s5 += lk * (y - s5);
				y = s5;
			}
		}
		if (bad(y)) { reset(); y = 0; }
		return y;
	}
};

// A loop's return: variable phase (all-pass), DC blocker, polarity, channel clipper
struct ReturnProc {
	float x1 = 0, y1 = 0, dx = 0, dy = 0;
	void reset() { x1 = y1 = dx = dy = 0; }
	float process(float v, float a, bool useAp, float sgn, float dcc) {
		float w = bad(v) ? 0.f : v;
		if (useAp) {
			float yy = a * w + x1 - a * y1;
			x1 = w;
			y1 = bad(yy) ? 0.f : yy;
			w = y1;
		}
		float d = w - dx + dcc * dy;
		dx = w;
		dy = bad(d) ? 0.f : d;
		return chclip(dy * sgn);
	}
};

struct Smooth {
	float s = 0;
	float step(float t, float k) { s += (t - s) * k; return s; }
};

// Plain loop (no effect patched in): the send comes back after LOOP ms. Linear interpolation like gen~.
struct Delay {
	std::vector<float> buf;
	int w = 0;
	void resize(int n) { buf.assign(n, 0.f); w = 0; }
	void clear() { std::fill(buf.begin(), buf.end(), 0.f); }
	void write(float x) { buf[w] = x; if (++w >= (int)buf.size()) w = 0; }
	float read(float d) const {
		int n = buf.size();
		int i = (int)d;
		float f = d - i;
		int ia = w - i; while (ia < 0) ia += n;
		int ib = ia - 1; if (ib < 0) ib += n;
		return buf[ia] + (buf[ib] - buf[ia]) * f;
	}
};

struct Params {
	float pre[3] = {0.7071f, 0.7071f, 0.7071f};
	float hpf[3] = {0, 0, 0};
	float lpf[3] = {1, 1, 1};
	float makeup[3] = {0.5f, 0.5f, 0.5f};
	float phase[3] = {0, 0, 0};
	bool slope[3] = {false, false, false};  // true = 12 dB
	bool inv[3] = {false, false, false};
	bool on[3] = {true, true, true};
	float fb[3][3] = {};                     // [from][to]
	float dry = 0, wet = 0.7071f, master = 0.7071f;
	float padX = 0.5f, padY = 0.5f;
	int trails = 0;                          // 0 NONE, 1 SENDS, 2 ALL
	bool safety = true;
	float loopMs = 2.7f;                     // 0.02 ... 50
};

// The mix pad: A up-right, B down, C up-left, equal power
inline void padGains(float x, float y, float g[3]) {
	float px = 2 * x - 1, py = 2 * y - 1;
	float len = std::sqrt(px * px + py * py);
	float k = len > 1 ? 1 / len : 1;
	px *= k; py *= k;
	float a = std::max(0.f, (1 + 2 * (px * 0.8660254f - py * 0.5f)) / 3);
	float b = std::max(0.f, (1 + 2 * py) / 3);
	float c = std::max(0.f, (1 + 2 * (-px * 0.8660254f - py * 0.5f)) / 3);
	float s = a + b + c;
	g[0] = s > 0 ? std::sqrt(a / s) : 0.57735f;
	g[1] = s > 0 ? std::sqrt(b / s) : 0.57735f;
	g[2] = s > 0 ? std::sqrt(c / s) : 0.57735f;
}

struct Engine {
	Params p;
	float sr = 48000.f;

	// Control-rate values (update())
	Coefs hc[3], lc[3];
	float hk[3] = {}, lk[3] = {}, ap[3] = {};
	bool useH[3] = {}, useL[3] = {}, useAp[3] = {}, pingGate[3] = {};
	float tPre[3] = {}, tMix[3] = {}, tMk[3] = {}, tSg[3] = {}, tFb[3][3] = {}, tDry = 0, tMst = 0;
	float dcc = 0, ds = 1, kSm = 0.0015f;

	// State
	Smooth sPre[3], sMix[3], sMk[3], sSg[3], sFb[3][3], sDry, sMst;
	SendFilter filt[3][2];
	ReturnProc ret[3][2];
	Delay dly[3][2];
	int pingLeft = 0, pingLen = 1440;
	uint32_t rng = 0x9E3779B9u;

	// Per-sample results
	float send[3][2] = {};
	float loopIn[3] = {};   // what goes into each loop (left), for the display
	float loopOut[3] = {};  // each loop's share of the output (left)
	float padG[3] = {0.57735f, 0.57735f, 0.57735f};

	Engine() { setSampleRate(48000.f); }

	void setSampleRate(float s) {
		sr = s;
		kSm = 1.f - std::pow(1.f - 0.0015f, 48000.f / sr);  // about 15 ms at any rate
		int n = std::max(10000, (int)(sr * 0.05f) + 16);
		for (int i = 0; i < 3; i++)
			for (int c = 0; c < 2; c++) dly[i][c].resize(n);
		pingLen = std::max(1, (int)(sr * 0.03f));
		update();
	}

	void panic() {
		for (int i = 0; i < 3; i++)
			for (int c = 0; c < 2; c++) { filt[i][c].reset(); ret[i][c].reset(); dly[i][c].clear(); }
	}

	// PING: a 30 ms noise burst to kick the loops into life
	void ping() { pingLeft = pingLen; }

	// Turn the knob values in p into gains and coefficients. Call whenever p changes.
	void update() {
		float gi[3], gfi[3], gr[3], gfo[3];
		for (int i = 0; i < 3; i++) {
			gi[i] = gfi[i] = gr[i] = gfo[i] = 1;
			if (!p.on[i]) {
				gi[i] = 0;
				if (p.trails == 0) { gfi[i] = 0; gr[i] = 0; gfo[i] = 0; }
				else if (p.trails == 1) { gr[i] = 0; }
			}
		}
		padGains(p.padX, p.padY, padG);
		float wetg = gainMap(p.wet);
		float lim = sr * 0.45f;
		for (int i = 0; i < 3; i++) {
			tPre[i] = gainMap(p.pre[i]) * gi[i];
			tMix[i] = padG[i] * wetg * gr[i];
			tMk[i] = makeupMap(p.makeup[i]);
			tSg[i] = p.inv[i] ? -1.f : 1.f;
			for (int t = 0; t < 3; t++) tFb[i][t] = fbMap(p.fb[i][t]) * gfo[i] * gfi[t];

			float ph = std::min(phaseHz(p.phase[i]), lim);
			float ta = std::tan(kPi * ph / sr);
			ap[i] = (ta - 1) / (ta + 1);
			useAp[i] = p.phase[i] > 0.001f;

			float hf = std::min(hpfHz(p.hpf[i]), lim), lf = std::min(lpfHz(p.lpf[i]), lim);
			hc[i] = biquad(hf, true, sr);
			lc[i] = biquad(lf, false, sr);
			hk[i] = 1 - std::exp(-2 * kPi * hf / sr);
			lk[i] = 1 - std::exp(-2 * kPi * lf / sr);
			useH[i] = p.hpf[i] > 0.001f;
			useL[i] = p.lpf[i] < 0.999f;
			pingGate[i] = p.on[i];
		}
		tDry = gainMap(p.dry);
		tMst = gainMap(p.master);
		dcc = 1 - 2 * kPi * 8 / sr;
		float maxD = (float)dly[0][0].buf.size() - 2;
		ds = std::min(std::max(1.f, p.loopMs * sr / 1000.f), maxD);
	}

	float noise() {
		rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
		return (float)(int32_t)rng * (1.f / 2147483648.f);
	}

	// One sample. in[2] main input, rtn[3][2] returns from the loop effects,
	// fx[3] = that loop has an effect patched in (else it runs through its own delay).
	void process(const float in[2], const float rtn[3][2], const bool fx[3], float out[2]) {
		float pre[3], mix[3], mk[3], sg[3], fb[3][3];
		for (int i = 0; i < 3; i++) {
			pre[i] = sPre[i].step(tPre[i], kSm);
			mix[i] = sMix[i].step(tMix[i], kSm);
			mk[i] = sMk[i].step(tMk[i], kSm);
			sg[i] = sSg[i].step(tSg[i], kSm);
			for (int t = 0; t < 3; t++) fb[i][t] = sFb[i][t].step(tFb[i][t], kSm);
		}
		float dryg = sDry.step(tDry, kSm), mst = sMst.step(tMst, kSm);

		float nz = 0;
		if (pingLeft > 0) { nz = noise() * 0.6f * ((float)pingLeft / pingLen); pingLeft--; }

		// 1. RETURNS
		float r[3][2];
		for (int i = 0; i < 3; i++)
			for (int c = 0; c < 2; c++) {
				float e = fx[i] ? rtn[i][c] : dly[i][c].read(ds);
				r[i][c] = ret[i][c].process(e, ap[i], useAp[i], sg[i], dcc);
			}

		// 2. SENDS: input * PRE + ping + feedback from every loop -> HPF -> LPF -> MAKEUP
		for (int t = 0; t < 3; t++)
			for (int c = 0; c < 2; c++) {
				float v = in[c] * pre[t] + (pingGate[t] ? nz : 0.f)
				          + r[0][c] * fb[0][t] + r[1][c] * fb[1][t] + r[2][c] * fb[2][t];
				if (c == 0) loopIn[t] = v;
				float y = filt[t][c].process(v, hc[t], lc[t], hk[t], lk[t], p.slope[t], useH[t], useL[t]);
				float z = y * mk[t];
				z = p.safety ? softclip(z) : std::min(std::max(z, -16.f), 16.f);
				send[t][c] = z;
				dly[t][c].write(z);
			}

		// 3. OUTPUT: DRY + each loop's share (mix pad, WET) -> MASTER
		for (int c = 0; c < 2; c++) {
			float o = (in[c] * dryg + r[0][c] * mix[0] + r[1][c] * mix[1] + r[2][c] * mix[2]) * mst;
			out[c] = p.safety ? softclip(o) : std::min(std::max(o, -1.f), 1.f);
		}
		for (int i = 0; i < 3; i++) loopOut[i] = r[i][0] * mix[i];
	}
};

}  // namespace flux
