// Flux Plasma for VCV Rack: three-loop feedback mixer.
// The DSP is FluxEngine.hpp (a port of the Flux Plasma app / Max for Live engine).
// What's different from Live: each loop has SEND and RETURN jacks on the panel.
// Patching anything into a loop's RETURN does what TRACK on does in Live; with RETURN empty
// the loop runs through its own LOOP ms delay.
#include "plugin.hpp"
#include "FluxEngine.hpp"
#include "layout.hpp"

static const NVGcolor LOOP_COLORS[3] = {nvgRGB(0x40, 0xd6, 0xd1), nvgRGB(0x94, 0x75, 0xff), nvgRGB(0x9e, 0xc2, 0xfa)};
static const NVGcolor HOT = nvgRGB(0xff, 0x3d, 0x2e);
static const char* const LOOP_NAMES[3] = {"A", "B", "C"};
static const float VOLTS = 5.f;  // 1.0 full scale in the engine = 5 V in Rack

// Knob readouts in the same units as the app
struct FluxQuantity : ParamQuantity {
	enum Format { GAIN, MAKEUP, HPF, LPF, PHASE, FB };
	int format = GAIN;

	static std::string db(float g) {
		return g < 0.001f ? "-inf dB" : string::f("%+.1f dB", 20.f * std::log10(g));
	}
	static std::string hz(float f) {
		return f >= 1000.f ? string::f("%.1f kHz", f / 1000.f) : string::f("%.0f Hz", f);
	}
	std::string getDisplayValueString() override {
		float v = getValue();
		switch (format) {
			case GAIN: return db(flux::gainMap(v));
			case MAKEUP: return db(flux::makeupMap(v));
			case FB: return v < 0.001f ? "off" : string::f("%.0f%%", flux::fbMap(v) * 100.f);
			case HPF: return v < 0.001f ? "off" : hz(flux::hpfHz(v));
			case LPF: return v > 0.999f ? "off" : hz(flux::lpfHz(v));
			case PHASE: return v < 0.001f ? "off" : hz(flux::phaseHz(v));
		}
		return ParamQuantity::getDisplayValueString();
	}
};

struct FluxPlasma : Module {
	enum ParamId {
		ENUMS(PRE_PARAM, 3),
		ENUMS(MAKEUP_PARAM, 3),
		ENUMS(HPF_PARAM, 3),
		ENUMS(LPF_PARAM, 3),
		ENUMS(PHASE_PARAM, 3),
		ENUMS(SLOPE_PARAM, 3),
		ENUMS(INV_PARAM, 3),
		ENUMS(ON_PARAM, 3),
		ENUMS(FB_PARAM, 9),  // from * 3 + to
		LOOPMS_PARAM,
		TRAILS_PARAM,
		SAFETY_PARAM,
		PING_PARAM,
		PADX_PARAM,
		PADY_PARAM,
		DRY_PARAM,
		WET_PARAM,
		MASTER_PARAM,
		PARAMS_LEN
	};
	enum InputId {
		IN_L_INPUT,
		IN_R_INPUT,
		ENUMS(RET_L_INPUT, 3),
		ENUMS(RET_R_INPUT, 3),
		ENUMS(FB_CV_INPUT, 9),
		PADX_CV_INPUT,
		PADY_CV_INPUT,
		PING_INPUT,
		ENUMS(PRE_CV_INPUT, 3),  // added in 2.2.0; at the end so older patches keep their cables
		INPUTS_LEN
	};
	enum OutputId {
		OUT_L_OUTPUT,
		OUT_R_OUTPUT,
		ENUMS(SEND_L_OUTPUT, 3),
		ENUMS(SEND_R_OUTPUT, 3),
		OUTPUTS_LEN
	};
	enum LightId {
		ENUMS(ON_LIGHT, 3),
		ENUMS(SLOPE_LIGHT, 3),
		ENUMS(INV_LIGHT, 3),
		ENUMS(METER_S_LIGHT, 3),
		ENUMS(METER_R_LIGHT, 3),
		SAFETY_LIGHT,
		PING_LIGHT,
		LIGHTS_LEN
	};

	flux::Engine engine;
	dsp::ClockDivider controlDiv;
	dsp::SchmittTrigger pingTrigger;
	dsp::BooleanTrigger pingButton;
	dsp::PulseGenerator pingFlash;

	// Peak levels for the display and meters (written by the audio thread, read by the UI)
	float levIn[3] = {}, levOut[3] = {};
	float levDecay = 0.9999f;
	bool fxActive[3] = {};

	FluxPlasma() {
		config(PARAMS_LEN, INPUTS_LEN, OUTPUTS_LEN, LIGHTS_LEN);
		auto q = [&](int id, float def, const std::string& name, int fmt) {
			FluxQuantity* pq = configParam<FluxQuantity>(id, 0.f, 1.f, def, name);
			pq->format = fmt;
		};
		for (int i = 0; i < 3; i++) {
			std::string L = std::string("Loop ") + LOOP_NAMES[i] + " ";
			q(PRE_PARAM + i, 0.7071f, L + "pre (input level)", FluxQuantity::GAIN);
			q(MAKEUP_PARAM + i, 0.5f, L + "makeup", FluxQuantity::MAKEUP);
			q(HPF_PARAM + i, 0.f, L + "high-pass", FluxQuantity::HPF);
			q(LPF_PARAM + i, 1.f, L + "low-pass", FluxQuantity::LPF);
			q(PHASE_PARAM + i, 0.f, L + "phase (all-pass)", FluxQuantity::PHASE);
			configSwitch(SLOPE_PARAM + i, 0.f, 1.f, 0.f, L + "filter slope", {"6 dB/oct", "12 dB/oct"});
			configSwitch(INV_PARAM + i, 0.f, 1.f, 0.f, L + "return polarity", {"Normal", "Inverted"});
			configSwitch(ON_PARAM + i, 0.f, 1.f, 1.f, L + "on", {"Off", "On"});
			configInput(PRE_CV_INPUT + i, L + "pre CV (0-10 V adds the full range)");
			configInput(RET_L_INPUT + i, L + "return left (patching it = TRACK on)");
			configInput(RET_R_INPUT + i, L + "return right (normalled to left)");
			configOutput(SEND_L_OUTPUT + i, L + "send left");
			configOutput(SEND_R_OUTPUT + i, L + "send right");
		}
		for (int f = 0; f < 3; f++)
			for (int t = 0; t < 3; t++) {
				std::string name = f == t ? std::string("Loop ") + LOOP_NAMES[f] + " self feedback"
				                          : std::string("Feedback ") + LOOP_NAMES[f] + " → " + LOOP_NAMES[t];
				q(FB_PARAM + f * 3 + t, 0.f, name, FluxQuantity::FB);
				configInput(FB_CV_INPUT + f * 3 + t, name + " CV (0-10 V adds the full range)");
			}
		// LOOP ms: exponential knob, 0.02 ... 50 ms, default 2.7 ms
		configParam(LOOPMS_PARAM, 0.f, 1.f, std::log(2.7f / 0.02f) / std::log(2500.f), "Loop delay (loops without a return)", " ms", 2500.f, 0.02f);
		configSwitch(TRAILS_PARAM, 0.f, 2.f, 0.f, "Trails (what keeps running when a loop is off)", {"None: loop goes silent", "Sends: feedback stays alive", "All: only fresh input is cut"});
		configSwitch(SAFETY_PARAM, 0.f, 1.f, 1.f, "Safety", {"Off: hard clip", "On: soft clip"});
		configButton(PING_PARAM, "Ping (30 ms noise burst into every loop that is on)");
		configParam(PADX_PARAM, 0.f, 1.f, 0.5f, "Mix pad X", "%", 0.f, 100.f);
		configParam(PADY_PARAM, 0.f, 1.f, 0.5f, "Mix pad Y", "%", 0.f, 100.f);
		q(DRY_PARAM, 0.f, "Dry", FluxQuantity::GAIN);
		q(WET_PARAM, 0.7071f, "Wet", FluxQuantity::GAIN);
		q(MASTER_PARAM, 0.7071f, "Master", FluxQuantity::GAIN);
		configInput(IN_L_INPUT, "Left");
		configInput(IN_R_INPUT, "Right (normalled to left)");
		configInput(PADX_CV_INPUT, "Mix pad X CV (V/10 added)");
		configInput(PADY_CV_INPUT, "Mix pad Y CV (V/10 added)");
		configInput(PING_INPUT, "Ping trigger");
		configOutput(OUT_L_OUTPUT, "Left");
		configOutput(OUT_R_OUTPUT, "Right");
		configBypass(IN_L_INPUT, OUT_L_OUTPUT);
		configBypass(IN_R_INPUT, OUT_R_OUTPUT);
		controlDiv.setDivision(16);
	}

	void onReset() override {
		engine.panic();
	}

	void readControls() {
		flux::Params& p = engine.p;
		for (int i = 0; i < 3; i++) {
			p.pre[i] = clamp(params[PRE_PARAM + i].getValue() + inputs[PRE_CV_INPUT + i].getVoltageSum() / 10.f, 0.f, 1.f);
			p.makeup[i] = params[MAKEUP_PARAM + i].getValue();
			p.hpf[i] = params[HPF_PARAM + i].getValue();
			p.lpf[i] = params[LPF_PARAM + i].getValue();
			p.phase[i] = params[PHASE_PARAM + i].getValue();
			p.slope[i] = params[SLOPE_PARAM + i].getValue() > 0.5f;
			p.inv[i] = params[INV_PARAM + i].getValue() > 0.5f;
			p.on[i] = params[ON_PARAM + i].getValue() > 0.5f;
		}
		for (int f = 0; f < 3; f++)
			for (int t = 0; t < 3; t++) {
				int k = f * 3 + t;
				p.fb[f][t] = clamp(params[FB_PARAM + k].getValue() + inputs[FB_CV_INPUT + k].getVoltageSum() / 10.f, 0.f, 1.f);
			}
		p.loopMs = 0.02f * std::pow(2500.f, params[LOOPMS_PARAM].getValue());
		p.trails = (int)std::round(params[TRAILS_PARAM].getValue());
		p.safety = params[SAFETY_PARAM].getValue() > 0.5f;
		p.padX = clamp(params[PADX_PARAM].getValue() + inputs[PADX_CV_INPUT].getVoltageSum() / 10.f, 0.f, 1.f);
		p.padY = clamp(params[PADY_PARAM].getValue() + inputs[PADY_CV_INPUT].getVoltageSum() / 10.f, 0.f, 1.f);
		p.dry = params[DRY_PARAM].getValue();
		p.wet = params[WET_PARAM].getValue();
		p.master = params[MASTER_PARAM].getValue();
	}

	void process(const ProcessArgs& args) override {
		if (args.sampleRate != engine.sr) {
			engine.setSampleRate(args.sampleRate);
			levDecay = std::exp(-1.f / (0.12f * args.sampleRate));
		}
		bool ctrl = controlDiv.process();
		if (ctrl) {
			readControls();
			engine.update();
		}

		bool ping = pingTrigger.process(inputs[PING_INPUT].getVoltageSum(), 0.1f, 1.f);
		ping |= pingButton.process(params[PING_PARAM].getValue() > 0.5f);
		if (ping) {
			engine.ping();
			pingFlash.trigger(0.1f);
		}

		float in[2];
		in[0] = inputs[IN_L_INPUT].getVoltageSum() / VOLTS;
		in[1] = inputs[IN_R_INPUT].isConnected() ? inputs[IN_R_INPUT].getVoltageSum() / VOLTS : in[0];

		float rtn[3][2];
		bool fx[3];
		for (int i = 0; i < 3; i++) {
			bool l = inputs[RET_L_INPUT + i].isConnected(), r = inputs[RET_R_INPUT + i].isConnected();
			fx[i] = l || r;
			float vl = l ? inputs[RET_L_INPUT + i].getVoltageSum() / VOLTS : 0.f;
			float vr = r ? inputs[RET_R_INPUT + i].getVoltageSum() / VOLTS : vl;
			if (!l) vl = vr;
			rtn[i][0] = vl;
			rtn[i][1] = vr;
			fxActive[i] = fx[i];
		}

		float out[2];
		engine.process(in, rtn, fx, out);

		outputs[OUT_L_OUTPUT].setVoltage(out[0] * VOLTS);
		outputs[OUT_R_OUTPUT].setVoltage(out[1] * VOLTS);
		for (int i = 0; i < 3; i++) {
			// The engine lets sends reach +-16 with SAFETY off; at the jacks keep to Rack's +-12 V
			outputs[SEND_L_OUTPUT + i].setVoltage(clamp(engine.send[i][0] * VOLTS, -12.f, 12.f));
			outputs[SEND_R_OUTPUT + i].setVoltage(clamp(engine.send[i][1] * VOLTS, -12.f, 12.f));
			levIn[i] = std::max(std::fabs(engine.loopIn[i]), levIn[i] * levDecay);
			levOut[i] = std::max(std::fabs(engine.loopOut[i]), levOut[i] * levDecay);
		}

		if (ctrl) {
			for (int i = 0; i < 3; i++) {
				lights[ON_LIGHT + i].setBrightness(engine.p.on[i] ? 1.f : 0.f);
				lights[SLOPE_LIGHT + i].setBrightness(engine.p.slope[i] ? 1.f : 0.f);
				lights[INV_LIGHT + i].setBrightness(engine.p.inv[i] ? 1.f : 0.f);
				lights[METER_S_LIGHT + i].setBrightness(clamp(levIn[i], 0.f, 1.f));
				lights[METER_R_LIGHT + i].setBrightness(clamp(levOut[i] * 1.4f, 0.f, 1.f));
			}
			lights[SAFETY_LIGHT].setBrightness(engine.p.safety ? 1.f : 0.f);
		}
		lights[PING_LIGHT].setBrightness(pingFlash.process(args.sampleTime) ? 1.f : 0.f);
	}
};

// ---------------------------------------------------------------------------------------------
// Widgets

template <int I>
struct LoopLight : GrayModuleLightWidget {
	LoopLight() { addBaseColor(LOOP_COLORS[I]); }
};

// The round deck in the middle of the panel: three glowing cells (A up-right, B down, C up-left,
// like the slices around it) with plasma filaments to the mix-pad puck. Drag in it to move the puck,
// like the app's mix pad.
struct PlasmaDisplay : OpaqueWidget {
	FluxPlasma* module = nullptr;
	Vec dragPos;

	float margin() { return box.size.x * 0.17f; }
	Vec center() { return box.size.div(2.f); }
	float radius() { return box.size.x * 0.5f - margin(); }

	Vec vertex(int i) {
		static const float dx[3] = {0.8660254f, 0.f, -0.8660254f};
		static const float dy[3] = {-0.5f, 1.f, -0.5f};
		return center().plus(Vec(dx[i], dy[i]).mult(radius()));
	}
	Vec padToScreen(float x, float y) {
		return center().plus(Vec(2.f * x - 1.f, 2.f * y - 1.f).mult(radius()));
	}

	void setPad(Vec p) {
		if (!module) return;
		float r = radius();
		float x = clamp((p.x - center().x) / r * 0.5f + 0.5f, 0.f, 1.f);
		float y = clamp((p.y - center().y) / r * 0.5f + 0.5f, 0.f, 1.f);
		module->paramQuantities[FluxPlasma::PADX_PARAM]->setValue(x);
		module->paramQuantities[FluxPlasma::PADY_PARAM]->setValue(y);
	}

	void onButton(const ButtonEvent& e) override {
		// Round display: clicks outside the circle belong to the knobs around it
		if (e.pos.minus(center()).norm() > box.size.x * 0.5f) return;
		if (e.action == GLFW_PRESS && e.button == GLFW_MOUSE_BUTTON_LEFT) {
			e.consume(this);
			dragPos = e.pos;
			setPad(dragPos);
		}
	}
	void onDragMove(const DragMoveEvent& e) override {
		if (e.button != GLFW_MOUSE_BUTTON_LEFT) return;
		dragPos = dragPos.plus(e.mouseDelta.div(getAbsoluteZoom()));
		setPad(dragPos);
	}

	void draw(const DrawArgs& args) override {
		NVGcontext* vg = args.vg;
		Vec c = center();
		float r = radius();
		nvgBeginPath(vg);
		nvgCircle(vg, c.x, c.y, box.size.x * 0.5f);
		nvgFillColor(vg, nvgRGB(0, 0, 0));
		nvgFill(vg);
		// faint ring through the three cells
		nvgBeginPath(vg);
		nvgCircle(vg, c.x, c.y, r);
		nvgStrokeWidth(vg, 0.6f);
		nvgStrokeColor(vg, nvgRGBA(150, 120, 255, 22));
		nvgStroke(vg);
		OpaqueWidget::draw(args);
	}

	void drawLayer(const DrawArgs& args, int layer) override {
		if (layer == 1) drawPlasma(args.vg);
		OpaqueWidget::drawLayer(args, layer);
	}

	void drawPlasma(NVGcontext* vg) {
		float lin[3] = {0.35f, 0.35f, 0.35f}, lout[3] = {0.3f, 0.3f, 0.3f}, g[3];
		bool on[3] = {true, true, true};
		float px = 0.5f, py = 0.5f;
		if (module) {
			for (int i = 0; i < 3; i++) {
				lin[i] = module->levIn[i];
				lout[i] = module->levOut[i];
				on[i] = module->engine.p.on[i];
			}
			px = module->engine.p.padX;
			py = module->engine.p.padY;
		}
		flux::padGains(px, py, g);
		float t = (float)system::getTime();
		float rr = box.size.x * 0.15f;
		Vec puck = padToScreen(px, py);

		nvgSave(vg);
		nvgGlobalCompositeOperation(vg, NVG_LIGHTER);

		// Filaments from the puck to each cell, thicker and brighter the more of that loop you hear
		for (int i = 0; i < 3; i++) {
			Vec v = vertex(i);
			Vec d = v.minus(puck);
			float len = d.norm();
			if (len < 1e-3f) continue;
			Vec n = Vec(-d.y, d.x).div(len);
			float strength = g[i] * (0.25f + clamp(lout[i] * 2.f, 0.f, 1.f)) * (on[i] ? 1.f : 0.2f);
			for (int k = 0; k < 3; k++) {
				float ph = t * (1.3f + 0.4f * k) + i * 2.1f + k * 1.7f;
				float amp = len * (0.10f + 0.06f * k) * (0.5f + 0.5f * clamp(lin[i], 0.f, 1.5f));
				Vec c1 = puck.plus(d.mult(0.33f)).plus(n.mult(std::sin(ph) * amp));
				Vec c2 = puck.plus(d.mult(0.66f)).plus(n.mult(std::sin(ph * 1.37f + 1.f) * amp));
				nvgBeginPath(vg);
				nvgMoveTo(vg, puck.x, puck.y);
				nvgBezierTo(vg, c1.x, c1.y, c2.x, c2.y, v.x, v.y);
				NVGcolor col = LOOP_COLORS[i];
				col.a = clamp(strength * (0.55f - 0.12f * k), 0.f, 1.f);
				nvgStrokeColor(vg, col);
				nvgStrokeWidth(vg, 0.5f + 1.4f * strength);
				nvgStroke(vg);
			}
		}

		// Cells
		for (int i = 0; i < 3; i++) {
			Vec v = vertex(i);
			float dim = on[i] ? 1.f : 0.25f;
			float o = clamp(lout[i] * 2.5f, 0.f, 1.f) * dim;
			bool hot = lin[i] > 1.f;
			NVGcolor col = hot ? HOT : LOOP_COLORS[i];

			// inner glow: how much of this loop you hear
			NVGcolor ci = col, co = col;
			ci.a = 0.15f + 0.75f * o;
			co.a = 0.f;
			nvgBeginPath(vg);
			nvgCircle(vg, v.x, v.y, rr * 1.6f);
			nvgFillPaint(vg, nvgRadialGradient(vg, v.x, v.y, rr * 0.1f, rr * 1.6f, ci, co));
			nvgFill(vg);

			// membrane: what goes into the loop
			float li = clamp(lin[i], 0.f, 1.5f);
			NVGcolor cm = col;
			cm.a = (0.35f + 0.5f * clamp(li, 0.f, 1.f)) * dim;
			nvgBeginPath(vg);
			nvgCircle(vg, v.x, v.y, rr * (1.f + 0.18f * li));
			nvgStrokeColor(vg, cm);
			nvgStrokeWidth(vg, 0.8f + 1.6f * li);
			nvgStroke(vg);
		}

		// Puck
		nvgBeginPath(vg);
		nvgCircle(vg, puck.x, puck.y, rr * 0.9f);
		nvgFillPaint(vg, nvgRadialGradient(vg, puck.x, puck.y, 0.f, rr * 0.9f, nvgRGBA(255, 255, 255, 110), nvgRGBA(255, 255, 255, 0)));
		nvgFill(vg);
		nvgBeginPath(vg);
		nvgCircle(vg, puck.x, puck.y, mm2px(1.1f));
		nvgFillColor(vg, nvgRGB(255, 255, 255));
		nvgFill(vg);

		nvgRestore(vg);
	}
};

struct FluxPlasmaWidget : ModuleWidget {
	template <int I>
	void addLoop(FluxPlasma* module) {
		typedef FluxPlasma M;
		using namespace layout;
		addParam(createLightParamCentered<VCVLightLatch<MediumSimpleLight<LoopLight<I>>>>(mm2px(ON[I]), module, M::ON_PARAM + I, M::ON_LIGHT + I));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(PRE[I]), module, M::PRE_PARAM + I));
		addInput(createInputCentered<DarkPJ301MPort>(mm2px(PRE_CV[I]), module, M::PRE_CV_INPUT + I));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(MAKEUP[I]), module, M::MAKEUP_PARAM + I));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(HPF[I]), module, M::HPF_PARAM + I));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(LPF[I]), module, M::LPF_PARAM + I));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(PHASE[I]), module, M::PHASE_PARAM + I));
		addParam(createLightParamCentered<VCVLightLatch<MediumSimpleLight<LoopLight<I>>>>(mm2px(SLOPE[I]), module, M::SLOPE_PARAM + I, M::SLOPE_LIGHT + I));
		addParam(createLightParamCentered<VCVLightLatch<MediumSimpleLight<RedLight>>>(mm2px(INV[I]), module, M::INV_PARAM + I, M::INV_LIGHT + I));
		addChild(createLightCentered<SmallLight<LoopLight<I>>>(mm2px(METER_S[I]), module, M::METER_S_LIGHT + I));
		addChild(createLightCentered<SmallLight<LoopLight<I>>>(mm2px(METER_R[I]), module, M::METER_R_LIGHT + I));
		addOutput(createOutputCentered<DarkPJ301MPort>(mm2px(SEND_L[I]), module, M::SEND_L_OUTPUT + I));
		addOutput(createOutputCentered<DarkPJ301MPort>(mm2px(SEND_R[I]), module, M::SEND_R_OUTPUT + I));
		addInput(createInputCentered<DarkPJ301MPort>(mm2px(RET_L[I]), module, M::RET_L_INPUT + I));
		addInput(createInputCentered<DarkPJ301MPort>(mm2px(RET_R[I]), module, M::RET_R_INPUT + I));
	}

	FluxPlasmaWidget(FluxPlasma* module) {
		typedef FluxPlasma M;
		using namespace layout;
		setModule(module);
		setPanel(createPanel(asset::plugin(pluginInstance, "res/FluxPlasma.svg")));

		// The display goes in first, under the knobs of the inner ring that come close to its edge
		PlasmaDisplay* display = createWidget<PlasmaDisplay>(mm2px(DISPLAY[0]));
		display->box.size = mm2px(DISPLAY_SIZE);
		display->module = module;
		addChild(display);

		addChild(createWidget<ScrewBlack>(Vec(RACK_GRID_WIDTH, 0)));
		addChild(createWidget<ScrewBlack>(Vec(box.size.x - 2 * RACK_GRID_WIDTH, 0)));
		addChild(createWidget<ScrewBlack>(Vec(RACK_GRID_WIDTH, RACK_GRID_HEIGHT - RACK_GRID_WIDTH)));
		addChild(createWidget<ScrewBlack>(Vec(box.size.x - 2 * RACK_GRID_WIDTH, RACK_GRID_HEIGHT - RACK_GRID_WIDTH)));

		addLoop<0>(module);
		addLoop<1>(module);
		addLoop<2>(module);

		for (int k = 0; k < 9; k++) {
			addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(FB[k]), module, M::FB_PARAM + k));
			addInput(createInputCentered<DarkPJ301MPort>(mm2px(FB_CV[k]), module, M::FB_CV_INPUT + k));
		}

		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(LOOPMS[0]), module, M::LOOPMS_PARAM));
		addParam(createParamCentered<CKSSThree>(mm2px(TRAILS[0]), module, M::TRAILS_PARAM));
		addParam(createLightParamCentered<VCVLightLatch<MediumSimpleLight<WhiteLight>>>(mm2px(SAFETY[0]), module, M::SAFETY_PARAM, M::SAFETY_LIGHT));
		addParam(createLightParamCentered<VCVLightBezel<WhiteLight>>(mm2px(PING_BTN[0]), module, M::PING_PARAM, M::PING_LIGHT));

		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(PADX[0]), module, M::PADX_PARAM));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(PADY[0]), module, M::PADY_PARAM));
		addInput(createInputCentered<DarkPJ301MPort>(mm2px(PADX_CV[0]), module, M::PADX_CV_INPUT));
		addInput(createInputCentered<DarkPJ301MPort>(mm2px(PADY_CV[0]), module, M::PADY_CV_INPUT));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(DRY[0]), module, M::DRY_PARAM));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(WET[0]), module, M::WET_PARAM));
		addParam(createParamCentered<RoundSmallBlackKnob>(mm2px(MASTER[0]), module, M::MASTER_PARAM));

		addInput(createInputCentered<DarkPJ301MPort>(mm2px(IN_L[0]), module, M::IN_L_INPUT));
		addInput(createInputCentered<DarkPJ301MPort>(mm2px(IN_R[0]), module, M::IN_R_INPUT));
		addInput(createInputCentered<DarkPJ301MPort>(mm2px(PING_IN[0]), module, M::PING_INPUT));
		addOutput(createOutputCentered<DarkPJ301MPort>(mm2px(OUT_L[0]), module, M::OUT_L_OUTPUT));
		addOutput(createOutputCentered<DarkPJ301MPort>(mm2px(OUT_R[0]), module, M::OUT_R_OUTPUT));
	}

	void appendContextMenu(Menu* menu) override {
		FluxPlasma* module = getModule<FluxPlasma>();
		if (!module) return;
		menu->addChild(new MenuSeparator);
		menu->addChild(createMenuItem("Panic: clear all loops", "", [=]() { module->engine.panic(); }));
	}
};

Model* modelFluxPlasma = createModel<FluxPlasma, FluxPlasmaWidget>("FluxPlasma");
