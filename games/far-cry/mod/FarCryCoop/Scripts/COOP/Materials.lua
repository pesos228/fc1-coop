-- FarCryCoop: surface fixes, loaded by both the server rules (gamerules.lua) and the client rules
-- (ClientStuff.lua).
-- The AI's sight goes through "pierceable" surfaces (piercing_resistence 0: glass, metal fences,
-- canvas) and not through those of 2 (leaves, grass, the camp's camo nets: mat_obstruct). Canvas
-- walls, as the arched camo-covered shelters of the first camp of Training, hid nobody (owner's
-- playtest 2026-11-20, docs/specs/playtest-2026-11-20.md item 25, decided 2026-11-22): canvas gets
-- the 2 of leaves. Bullets still go through: they stop only at 15 (SDK WeaponClass.cpp,
-- rwi_separate_important_hits). Only the server's AI looks, but the same value stops the view ray
-- (name tags, the binoculars' range) at canvas, so clients set it too and see what the host sees.
-- Game:ReloadMaterialPhysics hands the Materials table's values to the physics. A material's script
-- runs when the level first uses it (until then Materials[name] has no gameplay_physic): returns
-- how many were set, so the server tries again until it is there.
COOP_MATERIAL_FIXES = {mat_canvas = 2}
function CoopMaterialFixes(side)
	local n = 0;
	for name, r in COOP_MATERIAL_FIXES do
		local m = Materials and Materials[name];
		if (m and m.gameplay_physic) then
			m.gameplay_physic.piercing_resistence = r;
			Game:ReloadMaterialPhysics(name);
			n = n + 1;
		end
	end
	if (n > 0) then CoopMonEvent(side, "materials fixed"); end
	return n;
end
