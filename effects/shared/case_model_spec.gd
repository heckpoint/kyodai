class_name CaseModelSpec
extends RefCounted

## Static platform -> physical keep-case geometry table.
## No external metadata or artwork required: models are picked from platform slug
## alone (plus optional manual override in Card Designer). Dimensions are real
## physical proportions normalized to box height = 1.0 world unit.

const MODEL_DVD := "dvd"
const MODEL_WII := "wii"
const MODEL_NGC := "ngc"
const MODEL_WIIU := "wiiu"
const MODEL_PS2 := "ps2"
const MODEL_PS3 := "ps3"
const MODEL_PS4 := "ps4"
const MODEL_PS5 := "ps5"
const MODEL_PSX := "psx"
const MODEL_DS := "ds"
const MODEL_3DS := "3ds"
const MODEL_SWITCH := "switch"
const MODEL_PSP := "psp"
const MODEL_PSVITA := "psvita"
const MODEL_XBOX := "xbox"
const MODEL_XBOX360 := "xbox360"

## model_mode dropdown options in PhysicalCaseEffect (index 0 = Auto).
const MODEL_MODE_OPTIONS: Array[String] = [
	"Auto (by platform)",
	"Wii Case",
	"GameCube Case",
	"PS2 / DVD Case",
	"PS3 Case",
	"PS4 Case",
	"PS5 Case",
	"PS1 Jewel Case",
	"Switch Case",
	"DS Case",
	"3DS Case",
	"PSP Case",
	"Xbox Case",
	"Xbox 360 Case",
]

const _MODEL_MODE_MAP: Dictionary = {
	1: MODEL_WII,
	2: MODEL_NGC,
	3: MODEL_DVD,
	4: MODEL_PS3,
	5: MODEL_PS4,
	6: MODEL_PS5,
	7: MODEL_PSX,
	8: MODEL_SWITCH,
	9: MODEL_DS,
	10: MODEL_3DS,
	11: MODEL_PSP,
	12: MODEL_XBOX,
	13: MODEL_XBOX360,
}

## Alias-normalized platform slugs -> spec id. Covers RomM slugs used by
## game.platform_slug as well as common aliases from custom RomM platforms.
const _SLUG_MAP: Dictionary = {
	"wii": MODEL_WII,
	"ngc": MODEL_NGC,
	"gamecube": MODEL_NGC,
	"gc": MODEL_NGC,
	"wiiu": MODEL_WIIU,
	"wii-u": MODEL_WIIU,
	"ps2": MODEL_PS2,
	"ps3": MODEL_PS3,
	"ps4": MODEL_PS4,
	"ps5": MODEL_PS5,
	"psx": MODEL_PSX,
	"ps1": MODEL_PSX,
	"ps": MODEL_PSX,
	"playstation": MODEL_PSX,
	"psx-ps1": MODEL_PSX,
	"ds": MODEL_DS,
	"nds": MODEL_DS,
	"nintendo-ds": MODEL_DS,
	"3ds": MODEL_3DS,
	"n3ds": MODEL_3DS,
	"new3ds": MODEL_3DS,
	"new-3ds": MODEL_3DS,
	"nintendo-3ds": MODEL_3DS,
	"switch": MODEL_SWITCH,
	"switch-2": MODEL_SWITCH,
	"switch2": MODEL_SWITCH,
	"psp": MODEL_PSP,
	"psvita": MODEL_PSVITA,
	"ps-vita": MODEL_PSVITA,
	"vita": MODEL_PSVITA,
	"xbox": MODEL_XBOX,
	"xbox360": MODEL_XBOX360,
	"xbox-360": MODEL_XBOX360,
	"xboxone": MODEL_XBOX,
	"xbox-one": MODEL_XBOX,
	"xboxseries": MODEL_XBOX,
	"xbox-series": MODEL_XBOX,
	# Optical-media / PC platforms get a standard DVD keep case in Auto mode.
	"pc": MODEL_DVD,
	"win": MODEL_DVD,
	"windows": MODEL_DVD,
	"steam": MODEL_DVD,
	"linux": MODEL_DVD,
	"mac": MODEL_DVD,
	"dos": MODEL_DVD,
	"scummvm": MODEL_DVD,
}

## Spec fields (all linear lengths in box-height units, H = 1.0):
## - face_w: outer box width / height
## - depth: outer box depth / height (thickness)
## - shell: outer plastic color
## - band: synthesized spine console band color
## - band_h: spine band height as fraction of box height
const _SPECS: Dictionary = {
	MODEL_DVD: {
		"face_w": 0.710, "depth": 0.096,
		"shell": Color("#191b20"), "band": Color("#242830"), "band_h": 0.085,
	},
	MODEL_WII: {
		"face_w": 0.712, "depth": 0.096,
		"shell": Color("#f2f3f5"), "band": Color("#dfe3e9"), "band_h": 0.085,
	},
	MODEL_NGC: {
		"face_w": 0.712, "depth": 0.096,
		"shell": Color("#202329"), "band": Color("#343943"), "band_h": 0.085,
	},
	MODEL_WIIU: {
		"face_w": 0.707, "depth": 0.096,
		"shell": Color("#2a9fd8"), "band": Color("#1f86bb"), "band_h": 0.085,
	},
	MODEL_PS2: {
		"face_w": 0.710, "depth": 0.096,
		"shell": Color("#15171b"), "band": Color("#23272f"), "band_h": 0.085,
	},
	MODEL_PS3: {
		"face_w": 0.794, "depth": 0.094,
		"shell": Color("#202938"), "band": Color("#1b2332"), "band_h": 0.080,
	},
	MODEL_PS4: {
		"face_w": 0.789, "depth": 0.100,
		"shell": Color("#1c3f8f"), "band": Color("#1d4bb5"), "band_h": 0.080,
	},
	MODEL_PS5: {
		"face_w": 0.789, "depth": 0.100,
		"shell": Color("#2a4fa6"), "band": Color("#1e4294"), "band_h": 0.080,
	},
	MODEL_PSX: {
		"face_w": 1.136, "depth": 0.105,
		"shell": Color("#d5dbe4"), "band": Color("#2c313b"), "band_h": 0.090,
		# Slim clear-silver jewel-case plastic lip around the booklet insert.
	},
	MODEL_DS: {
		"face_w": 1.096, "depth": 0.145,
		"shell": Color("#e9edf2"), "band": Color("#dfe4ec"), "band_h": 0.090,
	},
	MODEL_3DS: {
		"face_w": 1.096, "depth": 0.145,
		"shell": Color("#f3f4f6"), "band": Color("#e6e9ef"), "band_h": 0.090,
	},
	MODEL_SWITCH: {
		"face_w": 0.618, "depth": 0.088,
		"shell": Color("#d3d7dd"), "band": Color("#d92b2b"), "band_h": 0.065,
	},
	MODEL_PSP: {
		"face_w": 0.578, "depth": 0.105,
		"shell": Color("#17191d"), "band": Color("#252932"), "band_h": 0.080,
	},
	MODEL_PSVITA: {
		"face_w": 0.650, "depth": 0.100,
		"shell": Color("#1d2638"), "band": Color("#1b4bb8"), "band_h": 0.080,
	},
	MODEL_XBOX: {
		"face_w": 0.710, "depth": 0.096,
		"shell": Color("#15171b"), "band": Color("#107c10"), "band_h": 0.085,
	},
	MODEL_XBOX360: {
		"face_w": 0.710, "depth": 0.096,
		"shell": Color("#2f6b2a"), "band": Color("#2f6b2a"), "band_h": 0.085,
	},
}


static func spec_for_id(model_id: String) -> Dictionary:
	return _SPECS.get(model_id, _SPECS[MODEL_DVD]).duplicate()


static func has_platform_case(platform_slug: String) -> bool:
	var slug := platform_slug.strip_edges().to_lower()
	if slug == "":
		return false
	return _SLUG_MAP.has(slug) or _SLUG_MAP.has(slug.replace("_", "-"))


## Resolves the model id for a card.
## Returns {"id": String, "is_flat": bool} — is_flat is true when an unmapped
## platform should render via the normal flat base layer instead.
static func resolve(platform_slug: String, model_mode: int = 0, fallback_mode: int = 0) -> Dictionary:
	if model_mode != 0 and _MODEL_MODE_MAP.has(model_mode):
		return {"id": _MODEL_MODE_MAP[model_mode], "is_flat": false}
	var slug := platform_slug.strip_edges().to_lower()
	var mapped: String = _SLUG_MAP.get(slug, _SLUG_MAP.get(slug.replace("_", "-"), ""))
	if mapped != "":
		return {"id": mapped, "is_flat": false}
	if fallback_mode == 1:
		return {"id": MODEL_DVD, "is_flat": true}
	return {"id": MODEL_DVD, "is_flat": false}
