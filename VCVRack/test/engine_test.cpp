// Reads params.txt + input.f32 (rows: inL inR retA_L retA_R retB_L retB_R retC_L retC_R), writes out.f32 (rows: outL outR 6 sends)
#include "../src/FluxEngine.hpp"
#include <cstdio>
#include <vector>
int main(int argc, char** argv) {
	FILE* pf = fopen(argv[1], "r");
	flux::Engine e; flux::Params& p = e.p; float v; bool fx[3];
	auto rd = [&]() { float x; if (fscanf(pf, "%f", &x) != 1) { fprintf(stderr, "param read\n"); exit(1); } return x; };
	for (int i = 0; i < 3; i++) p.pre[i] = rd();
	for (int i = 0; i < 3; i++) p.hpf[i] = rd();
	for (int i = 0; i < 3; i++) p.lpf[i] = rd();
	for (int i = 0; i < 3; i++) p.slope[i] = rd() > 0.5f;
	for (int i = 0; i < 3; i++) p.inv[i] = rd() > 0.5f;
	for (int i = 0; i < 3; i++) p.on[i] = rd() > 0.5f;
	for (int i = 0; i < 3; i++) p.makeup[i] = rd();
	for (int i = 0; i < 3; i++) p.phase[i] = rd();
	for (int i = 0; i < 3; i++) fx[i] = rd() > 0.5f;
	for (int f = 0; f < 3; f++) for (int t = 0; t < 3; t++) p.fb[f][t] = rd();
	p.dry = rd(); p.wet = rd(); p.master = rd(); p.padX = rd(); p.padY = rd();
	p.trails = (int)(rd() + 0.5f); p.safety = rd() > 0.5f; p.loopMs = rd();
	fclose(pf);
	e.setSampleRate(48000.f);
	FILE* in = fopen(argv[2], "rb"); FILE* out = fopen(argv[3], "wb");
	float row[8];
	while (fread(row, sizeof(float), 8, in) == 8) {
		float i2[2] = {row[0], row[1]}; float r[3][2] = {{row[2], row[3]}, {row[4], row[5]}, {row[6], row[7]}}; float o[2];
		e.process(i2, r, fx, o);
		float w[8] = {o[0], o[1], e.send[0][0], e.send[0][1], e.send[1][0], e.send[1][1], e.send[2][0], e.send[2][1]};
		fwrite(w, sizeof(float), 8, out);
	}
	fclose(in); fclose(out);
}
