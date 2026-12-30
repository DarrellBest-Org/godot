class_name AaaAcoustics
extends RefCounted
## Pure architectural acoustics for the light audio path: octave-band absorption, Sabine and Eyring RT60,
## early-reflection delay mapped to Godot's AudioEffectReverb, field-incidence mass-law wall transmission loss,
## composite door transmission, and opening bend diffraction. No external dependencies; a future Steam Audio
## backend can replace the solver while reusing these material names and room parameters.
##
## Octave bands (Hz): 125, 250, 500, 1000, 2000, 4000.
## Sources:
## - Absorption (random-incidence alpha, ISO 354): Harris, Handbook of Acoustical Measurements and Noise Control
##   (3rd ed., McGraw-Hill); Everest & Pohlmann, Master Handbook of Acoustics (6th ed.); Egan, Architectural
##   Acoustics; PTB room-acoustics database (water surface, glazed ceramic tile).
## - Transmission loss (surface mass m in kg/m^2, field-incidence mass law TL_field = TL_0 - 5 dB for 0..78 deg
##   and composite opening law): Beranek & Ver, Noise and Vibration Control Engineering (2nd ed., Ch. 11); Harris
##   (3rd ed., Ch. 31).

const SPEED_OF_SOUND_M_S := 343.2  ## Air at 20 C (m/s).
const AIR_IMPEDANCE_PA_S_M := 413.3  ## rho_0 * c at 20 C (Pa*s/m).
const SABINE_CONSTANT_S_M := 0.161  ## 24 * ln(10) / c at 20 C (s/m).
const BAND_COUNT := 6
const BANDS_HZ: PackedFloat32Array = [125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0]
const FREEVERB_COMB_S := 0.03075  ## Mean Freeverb comb delay in Godot AudioEffectReverb (1356 / 44100 s).
const MIN_CUTOFF_HZ := 250.0
const MAX_CUTOFF_HZ := 20000.0
const MAX_RT60_S := 30.0
const LN10 := 2.302585092994046
const LN2 := 0.6931471805599453

## Random-incidence absorption alpha(f) at [125, 250, 500, 1000, 2000, 4000] Hz.
const ABSORPTION: Dictionary[String, Array] = {
	"tile": [0.01, 0.01, 0.01, 0.01, 0.02, 0.02],  # Glazed ceramic tile (Egan; PTB)
	"carpet": [0.08, 0.24, 0.57, 0.69, 0.71, 0.73],  # Heavy carpet on foam pad (Harris)
	"plaster": [0.02, 0.02, 0.03, 0.04, 0.04, 0.05],  # Gypsum plaster on masonry (Everest)
	"ceiling_tile": [0.50, 0.70, 0.75, 0.85, 0.85, 0.80],  # Suspended mineral-fibre tile (Harris)
	"water": [0.01, 0.01, 0.01, 0.01, 0.02, 0.02],  # Open pool water surface (PTB; Egan)
	"concrete": [0.01, 0.01, 0.02, 0.02, 0.02, 0.03],  # Smooth poured concrete (Everest)
	"drywall": [0.29, 0.10, 0.05, 0.04, 0.07, 0.09],  # 13 mm gypsum board on studs (Harris)
	"wood": [0.15, 0.11, 0.10, 0.07, 0.06, 0.07],  # Solid timber panel / door (Everest)
	"brick": [0.03, 0.03, 0.03, 0.04, 0.05, 0.07],  # Unpainted clay brick (Egan)
	"glass": [0.18, 0.06, 0.04, 0.03, 0.02, 0.02],  # 6 mm window glass (Harris)
}

## Wall / door surface mass density m (kg/m^2) for the field-incidence mass law (Beranek & Ver Ch. 11; Harris).
const SURFACE_MASS_KG_M2: Dictionary[String, float] = {
	"concrete": 345.0,  # 150 mm poured concrete (~2300 kg/m^3)
	"brick": 200.0,  # 110 mm solid clay brick (~1800 kg/m^3)
	"tile": 180.0,  # Glazed tile on 100 mm masonry
	"wood": 26.0,  # 44 mm solid-core timber door (~600 kg/m^3)
	"plaster": 24.0,  # Double-skin plaster / rendered partition
	"glass": 15.0,  # 6 mm float glass (2500 kg/m^3)
	"drywall": 10.5,  # Single 13 mm gypsum wallboard leaf
	"ceiling_tile": 4.5,  # 16 mm mineral-fibre tile
	"carpet": 3.0,  # Heavy carpet + pad
	"water": 1000.0,  # Deep water barrier
}


static func normalize_material(material: String) -> String:
	return material.strip_edges().to_lower().replace(" ", "_")


static func absorption_for(material: String) -> PackedFloat32Array:
	var key := normalize_material(material)
	var row: Array = ABSORPTION[key] if ABSORPTION.has(key) else ABSORPTION["concrete"]
	return PackedFloat32Array(row)


static func surface_mass_for(material: String) -> float:
	var key := normalize_material(material)
	return SURFACE_MASS_KG_M2[key] if SURFACE_MASS_KG_M2.has(key) else SURFACE_MASS_KG_M2["plaster"]


## Field-incidence mass-law transmission loss (dB) at `freq_hz` (Hz) for surface mass `mass_kg_m2` (kg/m^2).
## Smoothly tends to 0 dB as f*m -> 0 and approaches 20*log10(f*m) - 47.4 dB for f*m >> 130 kg/(m^2*s).
static func mass_law_tl_db(freq_hz: float, mass_kg_m2: float) -> float:
	if freq_hz <= 0.0 or mass_kg_m2 <= 0.0:
		return 0.0
	var x := PI * freq_hz * mass_kg_m2 / AIR_IMPEDANCE_PA_S_M
	var x2 := x * x
	return maxf(0.0, 10.0 * log(1.0 + x2) / LN10 - 5.0 * (x2 / (1.0 + x2)))


## Returns 6-band mass-law transmission loss (dB) for a material name or surface mass (kg/m^2).
static func wall_tl_bands(material_or_mass: Variant) -> PackedFloat32Array:
	var mass := float(material_or_mass) if (material_or_mass is float or material_or_mass is int) \
			else surface_mass_for(String(material_or_mass))
	var out := PackedFloat32Array()
	out.resize(BAND_COUNT)
	for k in BAND_COUNT:
		out[k] = mass_law_tl_db(BANDS_HZ[k], mass)
	return out


## Composite transmission loss (dB) for an opening with `open_fraction` (0..1) and closed leaf `door_tl` (zero alloc).
static func fill_portal_tl(open_fraction: float, door_tl: PackedFloat32Array, out: PackedFloat32Array) -> void:
	var o := clampf(open_fraction, 0.0, 1.0)
	var closed := 1.0 - o
	for k in BAND_COUNT:
		var tau := o + closed * pow(10.0, -door_tl[k] * 0.1)
		out[k] = maxf(0.0, -10.0 * log(maxf(tau, 1e-12)) / LN10)


## Pink-spectrum (equal energy per octave) broadband attenuation (dB) from 6 octave-band losses (dB).
static func broadband_loss_db(bands_db: PackedFloat32Array) -> float:
	var sum_tau := 0.0
	for k in BAND_COUNT:
		sum_tau += pow(10.0, -bands_db[k] * 0.1)
	return maxf(0.0, -10.0 * log(maxf(sum_tau / float(BAND_COUNT), 1e-12)) / LN10)


## Low-pass cutoff (Hz) from high-vs-low spectral tilt across the 6 octave bands.
static func bands_cutoff_hz(bands_db: PackedFloat32Array) -> float:
	var tilt := maxf(0.0, 0.5 * (bands_db[4] + bands_db[5] - bands_db[0] - bands_db[1]))
	return clampf(MAX_CUTOFF_HZ * pow(2.0, -tilt / 5.0), MIN_CUTOFF_HZ, MAX_CUTOFF_HZ)


## Smooth opening-bend diffraction loss (dB): 0 dB straight, 8.49 dB at 90 deg, 12 dB at 180 deg.
static func bend_loss_db(angle_rad: float) -> float:
	return 12.0 * sin(clampf(angle_rad, 0.0, PI) * 0.5)


## Low-pass cutoff (Hz) from cumulative bend factor `sum(sin(theta_i / 2))`.
static func bend_cutoff_hz(bend_sum: float) -> float:
	return clampf(MAX_CUTOFF_HZ * pow(2.0, -3.5 * clampf(bend_sum, 0.0, 2.0)), MIN_CUTOFF_HZ, MAX_CUTOFF_HZ)


## Cascaded cutoff (Hz) of two first-order low-pass stages; open stages (>= MAX_CUTOFF_HZ) pass unchanged.
static func cascade_cutoff_hz(a_hz: float, b_hz: float) -> float:
	if a_hz >= MAX_CUTOFF_HZ - 1.0:
		return clampf(b_hz, MIN_CUTOFF_HZ, MAX_CUTOFF_HZ)
	if b_hz >= MAX_CUTOFF_HZ - 1.0:
		return clampf(a_hz, MIN_CUTOFF_HZ, MAX_CUTOFF_HZ)
	return clampf(1.0 / sqrt(1.0 / maxf(a_hz * a_hz, 1.0) + 1.0 / maxf(b_hz * b_hz, 1.0)), MIN_CUTOFF_HZ, MAX_CUTOFF_HZ)


## Sabine RT60 (s) per octave band: 0.161 * V / sum(S_i * alpha_i).
static func sabine_rt60(volume_m3: float, surface_areas: Dictionary) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(BAND_COUNT)
	if volume_m3 <= 0.0:
		return out
	var abs_sum := _equivalent_absorption(surface_areas)
	for k in BAND_COUNT:
		out[k] = minf(MAX_RT60_S, SABINE_CONSTANT_S_M * volume_m3 / abs_sum[k]) if abs_sum[k] > 1e-6 else MAX_RT60_S
	return out


## Norris-Eyring RT60 (s) per octave band: 0.161 * V / (-S * ln(1 - alpha_bar)).
static func eyring_rt60(volume_m3: float, surface_areas: Dictionary) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(BAND_COUNT)
	var area := total_surface_area(surface_areas)
	if volume_m3 <= 0.0 or area <= 1e-6:
		return out
	var abs_sum := _equivalent_absorption(surface_areas)
	for k in BAND_COUNT:
		var denom := -area * log(1.0 - clampf(abs_sum[k] / area, 0.0, 0.999))
		out[k] = minf(MAX_RT60_S, SABINE_CONSTANT_S_M * volume_m3 / denom) if denom > 1e-6 else MAX_RT60_S
	return out


static func total_surface_area(surface_areas: Dictionary) -> float:
	var total := 0.0
	for key in surface_areas:
		total += maxf(0.0, float(surface_areas[key]))
	return total


## Early-reflection delay (ms) from room mean free path (4*V/S) / c.
static func early_reflection_delay_ms(volume_m3: float, surface_area_m2: float) -> float:
	return (4.0 * volume_m3 / (surface_area_m2 * SPEED_OF_SOUND_M_S)) * 1000.0 \
			if volume_m3 > 0.0 and surface_area_m2 > 1e-6 else 0.0


## Computes Sabine & Eyring RT60 per octave band and maps the room onto Godot's AudioEffectReverb.
static func room_reverb(volume_m3: float, surface_areas: Dictionary) -> Dictionary:
	var sabine := sabine_rt60(volume_m3, surface_areas)
	var eyring := eyring_rt60(volume_m3, surface_areas)
	var area := maxf(total_surface_area(surface_areas), 1e-6)
	var abs_sum := _equivalent_absorption(surface_areas)
	var alpha_mid := clampf(0.5 * (abs_sum[2] + abs_sum[3]) / area, 0.0, 1.0)
	var alpha_high := clampf(0.5 * (abs_sum[4] + abs_sum[5]) / area, 0.0, 1.0)
	var rt_mid := 0.5 * (eyring[2] + eyring[3])
	var rt_high := 0.5 * (eyring[4] + eyring[5])
	var early_ms := early_reflection_delay_ms(volume_m3, area)
	# Invert Godot Freeverb comb feedback g = 0.70 + 0.28 * room_size where RT60 = -3*ln(10)*tau / ln(g).
	var comb_gain := exp(-3.0 * LN10 * FREEVERB_COMB_S / maxf(rt_mid, 0.05))
	return {
		"auto": true,
		"rt60_sabine": sabine,
		"rt60_eyring": eyring,
		"rt60_mid_s": rt_mid,
		"rt60_high_s": rt_high,
		"early_delay_ms": early_ms,
		"room_size": clampf((comb_gain - 0.70) / 0.28, 0.0, 1.0),
		"damping": clampf(
			0.10 + 0.85 * (1.0 - exp(-0.5 / maxf(rt_high, 0.05))) * lerpf(0.5, 1.0, alpha_high), 0.05, 0.95
		),
		"wet": clampf(0.04 + 0.46 * (1.0 - exp(-rt_mid * 0.5)) * (1.0 - alpha_mid), 0.02, 0.55),
		"predelay_msec": clampf(early_ms, 5.0, 500.0),
		"predelay_feedback": clampf(0.15 + 0.45 * (1.0 - alpha_mid), 0.10, 0.60),
	}


static func _equivalent_absorption(surface_areas: Dictionary) -> PackedFloat32Array:
	var sums := PackedFloat32Array([0.0, 0.0, 0.0, 0.0, 0.0, 0.0])
	for key in surface_areas:
		var area := maxf(0.0, float(surface_areas[key]))
		if area <= 0.0:
			continue
		var alpha := absorption_for(String(key))
		for k in BAND_COUNT:
			sums[k] += area * alpha[k]
	return sums
