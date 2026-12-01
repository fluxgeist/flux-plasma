#include "../src/FluxEngine.hpp"
#include <cstdio>
#include <chrono>
int main() {
	float rates[] = {44100, 48000, 96000, 192000};
	for (float sr : rates) for (int safety = 0; safety < 2; safety++) {
		flux::Engine e; e.setSampleRate(sr);
		for (int f = 0; f < 3; f++) for (int t = 0; t < 3; t++) e.p.fb[f][t] = 1.f;
		e.p.safety = safety; e.p.makeup[0] = 1; e.p.phase[1] = 0.8f; e.p.hpf[2] = 0.5f; e.p.slope[2] = true; e.p.lpf[0] = 0.3f; e.p.loopMs = 0.02f;
		e.p.master = 1; e.p.wet = 1; e.update(); e.ping();
		bool fx[3] = {false, false, false}; float rt[3][2] = {}; float in[2] = {0, 0}, out[2];
		float pk = 0, spk = 0; bool nan = false; int n = (int)sr * 5;
		auto t0 = std::chrono::steady_clock::now();
		for (int i = 0; i < n; i++) {
			if (i % 16 == 0) { e.p.loopMs = 0.02f + 49.f * (i % 48000) / 48000.f; e.update(); }  // sweep LOOP ms
			e.process(in, rt, fx, out);
			pk = std::max(pk, std::fabs(out[0])); spk = std::max(spk, std::fabs(e.send[0][0]));
			if (flux::bad(out[0]) || flux::bad(e.send[1][1])) nan = true;
		}
		double us = std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - t0).count();
		printf("sr %6.0f safety %d: out peak %.3f send peak %6.3f nan %d  CPU %.2f%% of realtime\n", sr, safety, pk, spk, nan, 100.0 * us / (n / sr * 1e6));
	}
}
