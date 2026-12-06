extends Node

const MOD_ID = "WindowGlass"
const DIR = "res://mods/WindowGlass/"
const CONFIG_DIR = "user://MCM/WindowGlass"
const MCM_PATH = "res://ModConfigurationMenu/Scripts/Doink Oink/MCM_Helpers.tres"
# Per weapon: crack decal size in metres.
const CRACK_SIZE = {"bullet": 0.55, "knife": 0.65, "grenade": 1.5}
# Pieces smaller than this (square metres) are dropped.
const MIN_AREA = 0.00001
# Time spent rebuilding broken panes in one frame, in microseconds.
const FRAME_BUDGET = 3000
# Falling pieces: they always vanish after this many seconds.
const SHARD_LIFE = 10.0
const MAX_SHARDS = 160
const NAMES = ["Intact", "Cracked", "Small hole", "Half broken", "Mostly broken", "Few shards", "Bullet holes", "Knife stabs", "Lower half: cracked", "Lower half: small hole", "Lower half: half broken", "Lower half: rim only", "Both bottom corners", "One bottom corner"]
# The lottery entries from 8 on: glass that is only left near the bottom.
# [shape name, how broken it counts as, what is left after it shatters]
const LOW = [["lowcrack", 3, "lowrest"], ["lowhole", 3, "lowrest"], ["lowhalf", 4, "lowrest"], ["lowrim", 4, "lowrest"], ["two", 4, "tworest"], ["one", 4, "onerest"]]

# 6 and 7 are intact glass that already has holes in it, 8 and up see LOW.
var weights = [3, 7, 12, 18, 25, 35, 12, 8, 5, 7, 9, 12, 14, 16]
# Percent of damaged glass (stages 1 to 4) that also has old holes.
var damaged_bullet = 25
var damaged_knife = 15
var collision_enabled = true
var session_seed = 0
var shapes = {}
var materials = {}
# Frames mesh file name -> [axis, depth, pane start, pane end, bottom, top]
var buildings = {}
var states = {}
var holders = []
var sounds = []
var breakable = true
var volume = 80
# Panes waiting to be rebuilt.
var queue = []
var playing = 0
var logged = 0
var falling = true
var shards = []
var shard_meshes = []
var weapons = []
var grenades = []
var game_data = null

func _ready():
	var rng = RandomNumberGenerator.new()
	rng.randomize()
	session_seed = rng.randi()
	shapes = JSON.parse_string(FileAccess.get_file_as_string(DIR + "shapes.json"))
	buildings = JSON.parse_string(FileAccess.get_file_as_string(DIR + "windows.json"))
	_load_sounds()
	_load_materials()
	_make_shard_meshes()
	_setup_mcm()
	get_tree().node_added.connect(_on_node_added)
	_scan(get_tree().root)
	print("[WindowGlass] ready, seed=", session_seed, " breakable=", breakable, " collision=", collision_enabled, " weights=", weights)

# All textures are loaded at start, so the first hit does not have to.
func _load_materials():
	for stage in shapes:
		for variant in shapes[stage].size():
			_material("glass_%s_%d" % [stage, variant])
	for kind in CRACK_SIZE:
		for variant in 3:
			_material("crack_%s_%d" % [kind, variant])

func _scan(node):
	_on_node_added(node)
	for child in node.get_children():
		_scan(child)

func _on_node_added(node):
	if node is MeshInstance3D and node.mesh != null and buildings.has(node.mesh.resource_path.get_file()):
		_add_glass.call_deferred(node)
		return
	var script = node.get_script()
	if script == null:
		return
	if script.resource_path == "res://Scripts/Explosion.gd":
		_explosion.call_deferred(node)
	elif script.resource_path == "res://Scripts/Grenade.gd":
		_track_grenade(node)
	elif script.resource_path == "res://Scripts/WeaponRig.gd":
		weapons.append(node)

func _add_glass(frames):
	if not is_instance_valid(frames) or not frames.is_inside_tree() or frames.has_meta("window_glass"):
		return
	frames.set_meta("window_glass", true)
	var building = frames.mesh.resource_path.get_file()
	var panes = buildings[building]
	var root = Node3D.new()
	root.name = "WindowGlass"
	root.transform = frames.transform
	frames.get_parent().add_child(root)
	var p = frames.global_position
	var house = "%s,%d,%d,%d" % [building, roundi(p.x), roundi(p.y), roundi(p.z)]
	var slot = _save_slot()
	var total = 0.0
	for w in weights:
		total += w
	if total <= 0:
		return
	for i in panes.size():
		var key = "%d|%s|%d" % [slot, house, i]
		if not states.has(key):
			var rng = RandomNumberGenerator.new()
			rng.seed = hash("%d|%s" % [session_seed, key])
			var roll = rng.randf() * total
			var stage = 0
			for s in weights.size():
				if weights[s] <= 0:
					continue
				stage = s
				roll -= weights[s]
				if roll < 0:
					break
			var old = ""
			var family = ""
			if stage >= 8:
				family = LOW[stage - 8][0]
				stage = LOW[stage - 8][1]
			elif stage >= 6:
				old = "bullet" if stage == 6 else "knife"
				stage = 0
			var shape = family if family != "" else str(stage)
			# stage, shape variant, mirrored, holes, low shape name or ""
			states[key] = [stage, rng.randi() % shapes[shape].size(), rng.randf() < 0.5, [], family]
			if old != "":
				states[key][3] = _old_holes(rng, _size(panes[i]), old)
			elif family != "" or (stage >= 1 and stage <= 4):
				var extra = rng.randf() * 100.0
				if extra < damaged_bullet:
					states[key][3] = _damaged_holes(rng, panes[i], states[key], "bullet")
				elif extra < damaged_bullet + damaged_knife:
					states[key][3] = _damaged_holes(rng, panes[i], states[key], "knife")
		var holder = Node3D.new()
		holder.set_meta("pane", panes[i])
		holder.set_meta("key", key)
		root.add_child(holder)
		holders.append(holder)
		_make_pane(holder)
	print("[WindowGlass] built ", building, " panes=", panes.size())

# Holes that were there before the player arrived: a few scattered shots,
# sometimes a tight group, or one to three knife stabs.
func _old_holes(rng, size, kind):
	var margin = 0.08 if kind == "bullet" else 0.18
	var low = Vector2(minf(margin, size.x * 0.3), minf(margin, size.y * 0.3))
	var high = size - low
	var group = kind == "bullet" and rng.randf() < 0.25
	var count = rng.randi_range(1, 3)
	if kind == "bullet":
		count = rng.randi_range(4, 6) if group else rng.randi_range(1, 4)
	var center = Vector2(rng.randf_range(low.x, high.x), rng.randf_range(low.y, high.y))
	var gap = 0.05 if group else (0.12 if kind == "bullet" else 0.2)
	var holes = []
	for attempt in 30:
		if holes.size() >= count:
			break
		var point
		if group:
			point = (center + Vector2.from_angle(rng.randf() * TAU) * rng.randf() * 0.2).clamp(low, high)
		else:
			point = Vector2(rng.randf_range(low.x, high.x), rng.randf_range(low.y, high.y))
		var free = true
		for hole in holes:
			if hole[1].distance_to(point) < gap:
				free = false
		if free:
			holes.append([kind, point, rng.randf() * TAU, rng.randi() % 1000000])
	return holes

# Old holes in glass that is already damaged. They are only put where there
# is still glass, preferably with glass all around them.
func _damaged_holes(rng, pane, state, kind):
	var pieces = _base_pieces(pane, state)
	var total = _total_area(pieces)
	if total < MIN_AREA:
		return []
	var most = 4 if kind == "bullet" else 2
	if state[0] == 4:
		most = 2 if kind == "bullet" else 1
	var count = rng.randi_range(1, most)
	var reach = 0.05 if kind == "bullet" else 0.08
	var gap = 0.12 if kind == "bullet" else 0.2
	var holes = []
	for i in count:
		var best = null
		var score = -1
		for attempt in 16:
			var point = _glass_point(rng, pieces, total)
			var free = true
			for hole in holes:
				if hole[1].distance_to(point) < gap:
					free = false
			if not free:
				continue
			var around = 0
			for k in 4:
				if _on_glass(pieces, point + Vector2.from_angle(k * TAU / 4.0) * reach):
					around += 1
			if around > score:
				best = point
				score = around
			if score == 4:
				break
		if best != null:
			holes.append([kind, best, rng.randf() * TAU, rng.randi() % 1000000])
	return holes

# A random point on the glass, every part of it equally likely.
func _glass_point(rng, pieces, total):
	var roll = rng.randf() * total
	var poly = pieces[0]
	for piece in pieces:
		poly = piece
		roll -= _area(piece)
		if roll < 0:
			break
	# Triangles only: the lottery shapes are lists of triangles.
	var side = sqrt(rng.randf())
	return poly[0].lerp(poly[1].lerp(poly[2], rng.randf()), side)

func _on_glass(pieces, point):
	for poly in pieces:
		if Geometry2D.is_point_in_polygon(point, poly):
			return true
	return false

# Multi Save Slots Reborn: every save slot has its own glass. 0 without the mod.
func _save_slot():
	if not Engine.has_meta("MultiSaveSlotsReborn"):
		return 0
	var controller = Engine.get_meta("MultiSaveSlotsReborn")
	if not is_instance_valid(controller):
		return 0
	var slot = controller.get("active_slot")
	return int(slot) if slot != null else 0

# Pane coordinates: x runs along the window, y runs down from its top, in metres.
func _local(pane, point):
	var along = pane[2] + point.x
	var y = pane[5] - point.y
	return Vector3(along, y, pane[1]) if pane[0] == "x" else Vector3(pane[1], y, along)

func _size(pane):
	return Vector2(pane[3] - pane[2], pane[5] - pane[4])

# Which set of shapes and textures a pane uses.
func _shape(state):
	return state[4] if state[4] != "" else str(state[0])

# What is left of low glass: the same corners or the bottom edge, only smaller.
func _rest(state):
	for entry in LOW:
		if entry[0] == state[4]:
			state[4] = entry[2]
	state[0] = 5
	state[3].clear()

# The lottery shape of a pane as convex polygons.
func _base_pieces(pane, state):
	var points = shapes[_shape(state)][state[1]]
	var size = _size(pane)
	var pieces = []
	for i in range(0, points.size(), 6):
		var poly = PackedVector2Array()
		for k in 3:
			var u = float(points[i + k * 2])
			var v = float(points[i + k * 2 + 1])
			poly.append(Vector2((1.0 - u if state[2] else u) * size.x, v * size.y))
		pieces.append(poly)
	return pieces

# The cut glass of a pane is kept, so a new hit only has to cut its own hole.
func _cache(holder):
	var state = states[holder.get_meta("key")]
	var shape = [state[0], state[1], state[2], state[4]]
	if holder.has_meta("cache"):
		var old = holder.get_meta("cache")
		if old.shape == shape and old.applied <= state[3].size():
			return old
	var pieces = _base_pieces(holder.get_meta("pane"), state)
	var cache = {"shape": shape, "applied": 0, "pieces": pieces, "cracks": [], "area": _total_area(pieces)}
	holder.set_meta("cache", cache)
	return cache

# Cuts the holes that are not in the cache yet. False if it ran out of time.
func _apply_holes(holder, deadline):
	var state = states[holder.get_meta("key")]
	var cache = _cache(holder)
	while cache.applied < state[3].size():
		if deadline > 0 and Time.get_ticks_usec() >= deadline:
			return false
		var hole = state[3][cache.applied]
		cache.applied += 1
		cache.pieces = _cut(cache.pieces, hole)
		for crack in cache.cracks:
			crack.polys = _cut(crack.polys, hole)
		_add_crack(cache, hole)
	return true

# Cracks around a hit, only on the glass that is left. Hits close together
# (shotgun pellets) share them.
func _add_crack(cache, hole):
	var span = CRACK_SIZE[hole[0]]
	for crack in cache.cracks:
		if crack.hole[0] == hole[0] and crack.hole[1].distance_to(hole[1]) < span * 0.35:
			return
	var quad = PackedVector2Array()
	for corner in [Vector2(-0.5, -0.5), Vector2(0.5, -0.5), Vector2(0.5, 0.5), Vector2(-0.5, 0.5)]:
		quad.append(hole[1] + (corner * span).rotated(hole[2]))
	var bounds = _bounds(quad)
	var polys = []
	for piece in cache.pieces:
		if bounds.intersects(_bounds(piece)):
			var poly = _inside(piece, quad)
			if _area(poly) >= MIN_AREA:
				polys.append(poly)
	cache.cracks.append({"hole": hole, "polys": polys})

# Jagged outline of a hole, as a fan of triangles around the hit point.
func _hole_fan(hole):
	var rng = RandomNumberGenerator.new()
	rng.seed = hole[3]
	var kind = hole[0]
	var count = 8
	if kind == "knife":
		count = 14
	elif kind == "grenade":
		count = 18
	var ring = []
	for i in count:
		var a = (i + rng.randf_range(-0.25, 0.25)) * TAU / count
		var spike = 1.3 if i % 2 == 0 else 0.75
		var offset
		if kind == "knife":
			# A long narrow stab, turned like the blade.
			offset = Vector2(cos(a) * 0.17, sin(a) * 0.045) * rng.randf_range(0.8, 1.2)
			offset *= 1.0 if i % 2 == 0 else 0.8
		elif kind == "grenade":
			offset = Vector2.from_angle(a) * 0.30 * spike * rng.randf_range(0.75, 1.2)
		else:
			offset = Vector2.from_angle(a) * 0.052 * spike * rng.randf_range(0.8, 1.2)
		ring.append(hole[1] + offset.rotated(hole[2]))
	var fan = []
	for i in count:
		fan.append(PackedVector2Array([hole[1], ring[i], ring[(i + 1) % count]]))
	return fan

func _cut(pieces, hole):
	var fan = _hole_fan(hole)
	var area = _bounds(fan[0])
	for triangle in fan:
		area = area.merge(_bounds(triangle))
	var result = []
	var near = []
	for poly in pieces:
		if area.intersects(_bounds(poly)):
			near.append(poly)
		else:
			result.append(poly)
	for triangle in fan:
		if near.is_empty():
			break
		var bounds = _bounds(triangle)
		var turn = _turn(triangle)
		var next = []
		for poly in near:
			if not bounds.intersects(_bounds(poly)) or _area(_inside(poly, triangle)) < MIN_AREA:
				next.append(poly)
				continue
			var rest = poly
			for i in triangle.size():
				var a = triangle[i]
				var b = triangle[(i + 1) % triangle.size()]
				var outer = _half(rest, a, b, -turn)
				if _area(outer) >= MIN_AREA:
					next.append(outer)
				rest = _half(rest, a, b, turn)
				if rest.size() < 3:
					break
		near = next
	result.append_array(near)
	return result

# The part of a polygon inside a convex polygon.
func _inside(poly, convex):
	var turn = _turn(convex)
	for i in convex.size():
		poly = _half(poly, convex[i], convex[(i + 1) % convex.size()], turn)
		if poly.size() < 3:
			break
	return poly

# The part of a convex polygon on one side of the line a-b.
func _half(poly, a, b, side):
	var out = PackedVector2Array()
	var edge = b - a
	for i in poly.size():
		var p = poly[i]
		var q = poly[(i + 1) % poly.size()]
		var dp = edge.cross(p - a) * side
		var dq = edge.cross(q - a) * side
		if dp >= 0.0:
			out.append(p)
		if (dp > 0.0 and dq < 0.0) or (dp < 0.0 and dq > 0.0):
			out.append(p.lerp(q, dp / (dp - dq)))
	return out

func _signed_area(poly):
	var total = 0.0
	for i in range(1, poly.size() - 1):
		total += (poly[i] - poly[0]).cross(poly[i + 1] - poly[0])
	return total * 0.5

func _turn(poly):
	return 1.0 if _signed_area(poly) >= 0.0 else -1.0

func _area(poly):
	return absf(_signed_area(poly)) if poly.size() >= 3 else 0.0

func _total_area(pieces):
	var total = 0.0
	for poly in pieces:
		total += _area(poly)
	return total

func _bounds(poly):
	var rect = Rect2(poly[0], Vector2.ZERO) if poly.size() > 0 else Rect2()
	for point in poly:
		rect = rect.expand(point)
	return rect

func _mesh_instance(verts, uvs, normal, material):
	var normals = PackedVector3Array()
	normals.resize(verts.size())
	normals.fill(normal)
	var arrays = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	var mesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var instance = MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return instance

func _make_pane(holder):
	_apply_holes(holder, 0)
	_build(holder)

# Puts the cached glass on screen and into the collision shape.
func _build(holder):
	var pane = holder.get_meta("pane")
	var state = states[holder.get_meta("key")]
	var size = _size(pane)
	var cache = _cache(holder)
	var normal = Vector3(0, 0, 1) if pane[0] == "x" else Vector3(1, 0, 0)
	if holder.has_meta("mesh"):
		holder.get_meta("mesh").queue_free()
	var visual = Node3D.new()
	holder.add_child(visual)
	holder.set_meta("mesh", visual)
	var verts = PackedVector3Array()
	var uvs = PackedVector2Array()
	for poly in cache.pieces:
		for i in range(1, poly.size() - 1):
			for point in [poly[0], poly[i], poly[i + 1]]:
				verts.append(_local(pane, point))
				var u = point.x / size.x
				uvs.append(Vector2(1.0 - u if state[2] else u, point.y / size.y))
	if not verts.is_empty():
		visual.add_child(_mesh_instance(verts, uvs, normal, _material("glass_%s_%d" % [_shape(state), state[1]])))
	# One mesh for all cracks that use the same texture.
	var groups = {}
	for crack in cache.cracks:
		var hole = crack.hole
		var key = "crack_%s_%d" % [hole[0], hole[3] % 3]
		if not groups.has(key):
			groups[key] = [[], []]
		var span = CRACK_SIZE[hole[0]]
		for poly in crack.polys:
			for i in range(1, poly.size() - 1):
				for point in [poly[0], poly[i], poly[i + 1]]:
					groups[key][0].append(_local(pane, point) + normal * 0.0015)
					groups[key][1].append((point - hole[1]).rotated(-hole[2]) / span + Vector2(0.5, 0.5))
	for key in groups:
		if not groups[key][0].is_empty():
			visual.add_child(_mesh_instance(PackedVector3Array(groups[key][0]), PackedVector2Array(groups[key][1]), normal, _material(key)))
	_build_collision(holder, pane, verts)

# The body is made once and only gets a new shape after that.
func _build_collision(holder, pane, verts):
	var body = _body(holder)
	if body == null:
		if not collision_enabled or verts.is_empty():
			return
		body = StaticBody3D.new()
		var surface = load("res://Scripts/Surface.gd")
		if surface != null:
			body.set_script(surface)
			body.set("surface", "Generic")
		var collider = CollisionShape3D.new()
		var concave = ConcavePolygonShape3D.new()
		concave.backface_collision = true
		collider.shape = concave
		body.add_child(collider)
		body.set_meta("holder", holder)
		body.set_meta("shape", concave)
		body.child_entered_tree.connect(_on_body_child.bind(body))
		holder.add_child(body)
		holder.set_meta("body", body)
	if verts.is_empty():
		body.collision_layer = 0
		body.collision_mask = 0
		return
	# Panes inside a solid game collider (the market slider doors) get their
	# collision just in front of both of its faces instead.
	var faces = verts
	if pane.size() > 6:
		faces = PackedVector3Array()
		for depth in pane[6]:
			for vert in verts:
				var moved = vert
				if pane[0] == "x":
					moved.z = depth
				else:
					moved.x = depth
				faces.append(moved)
	body.get_meta("shape").set_faces(faces)

# The game adds a hit effect as a child of whatever a bullet or knife hits.
func _on_body_child(child, body):
	var script = child.get_script()
	if script != null and script.resource_path == "res://Scripts/Hit.gd":
		var kind = "knife" if child.scene_file_path.ends_with("Hit_Knife.tscn") else "bullet"
		_log("hit " + kind)
		# Deferred: the game places the effect after adding it.
		_hit_pane.call_deferred(body, child, kind)

func _hit_pane(body, effect, kind):
	if not breakable or not is_instance_valid(body) or not body.has_meta("holder"):
		return
	if not is_instance_valid(effect):
		return
	var decal = effect.get_node_or_null("Decal")
	if decal != null:
		decal.hide()
	var holder = body.get_meta("holder")
	if not is_instance_valid(holder):
		return
	var angle = randf() * TAU
	if kind == "knife":
		# Follow the turn of the game's own knife mark.
		var blade = holder.global_transform.basis.inverse() * effect.global_transform.basis.x
		var pane = holder.get_meta("pane")
		var flat = Vector2(blade.x if pane[0] == "x" else blade.z, -blade.y)
		if flat.length() > 0.1:
			angle = flat.angle()
	var point = effect.global_position
	var scene = effect.scene_file_path
	_add_hole(holder, kind, point, angle)
	if kind == "bullet":
		_pass_through(body, point, scene)

# Bullets go through glass: the shot carries on behind the pane, hits what is
# there and damages it like the game does.
func _pass_through(first, point, scene):
	var weapon = null
	for w in weapons:
		if is_instance_valid(w) and w.is_inside_tree() and w.is_visible_in_tree():
			weapon = w
	if weapon == null:
		return
	if game_data == null:
		game_data = load("res://Resources/GameData.tres")
	var direction = (point - _eye(point)).normalized()
	var space = get_viewport().world_3d.direct_space_state
	var skip = [first.get_rid()]
	var from = point + direction * 0.03
	for i in 4:
		var query = PhysicsRayQueryParameters3D.create(from, from + direction * 300.0, 0xFFFFFFFF)
		query.exclude = skip
		var hit = space.intersect_ray(query)
		if hit.is_empty():
			return
		var collider = hit.collider
		if collider.has_meta("holder"):
			# Another pane behind: it breaks too.
			skip.append(collider.get_rid())
			_add_hole(collider.get_meta("holder"), "bullet", hit.position, randf() * TAU)
			from = hit.position + direction * 0.03
			continue
		if collider is Hitbox:
			collider.ApplyDamage(weapon.data.damage, game_data.playerVector, weapon.identifier)
			return
		if collider.owner is Mine:
			collider.owner.InstantDetonate()
			return
		if scene != "":
			var packed = load(scene)
			if packed != null:
				var mark = packed.instantiate()
				collider.add_child(mark)
				mark.global_position = hit.position
				mark.scale = Vector3.ONE / collider.global_transform.basis.get_scale()
				var normal = hit.normal
				if normal == Vector3.UP or normal == Vector3.DOWN:
					mark.look_at(hit.position + normal, Vector3.RIGHT)
				else:
					mark.look_at(hit.position + normal, Vector3.DOWN)
				mark.global_rotation.z = randf_range(-360, 360)
				mark.Emit()
				mark.PlayHit(collider.get("surface"))
		return

# Grenades fly through the glass instead of bouncing off it: they ignore every
# pane, and a ray from their last position to the new one finds the pane.
func _track_grenade(grenade):
	for h in holders:
		if is_instance_valid(h):
			var b = _body(h)
			if b != null:
				grenade.add_collision_exception_with(b)
	grenades.append([grenade, grenade.global_position])

func _grenade_flight():
	var space = get_viewport().world_3d.direct_space_state
	var alive = []
	for entry in grenades:
		var grenade = entry[0]
		if not is_instance_valid(grenade):
			continue
		var now = grenade.global_position
		if breakable and entry[1].distance_to(now) > 0.001:
			var query = PhysicsRayQueryParameters3D.create(entry[1], now, 0xFFFFFFFF)
			query.exclude = [grenade.get_rid()]
			var hit = space.intersect_ray(query)
			if not hit.is_empty() and hit.collider.has_meta("holder"):
				_on_grenade_contact(hit.collider, grenade, hit.position)
		entry[1] = now
		alive.append(entry)
	grenades = alive

func _on_grenade_contact(other, grenade, spot):
	if not breakable or not (other is Node) or not other.has_meta("holder"):
		return
	var holder = other.get_meta("holder")
	if not is_instance_valid(holder) or not is_instance_valid(grenade):
		return
	# One hole per pane for each grenade, however often it bounces on it.
	var done = grenade.get_meta("glass_hit", [])
	if done.has(holder.get_instance_id()):
		return
	done.append(holder.get_instance_id())
	grenade.set_meta("glass_hit", done)
	_add_hole(holder, "grenade", spot, randf() * TAU)

# Breaks a pane where it was hit, in a shape that depends on the weapon.
func _add_hole(holder, kind, world, angle):
	var pane = holder.get_meta("pane")
	var state = states[holder.get_meta("key")]
	var size = _size(pane)
	var local = holder.global_transform.affine_inverse() * world
	_log("hole %s stage=%d holes=%d at %s" % [kind, state[0], state[3].size(), str(local)])
	var along = local.x if pane[0] == "x" else local.z
	var point = Vector2(clampf(along - pane[2], 0.0, size.x), clampf(pane[5] - local.y, 0.0, size.y))
	if state[3].size() >= 24:
		if state[0] >= 5:
			return
		_shatter(state)
		_spill(holder, _away(holder, _eye(world)), 14)
	else:
		# A hit right on an existing hole of the same kind changes nothing.
		for hole in state[3]:
			if hole[0] == kind and hole[1].distance_to(point) < 0.035:
				return
		state[3].append([kind, point, angle, randi() % 1000000])
		# Thrown grenades push the glass away from themselves, other hits away
		# from the player.
		var away = _away(holder, world if kind == "grenade" else _eye(world))
		holder.set_meta("away", away)
		if kind == "grenade":
			_burst(holder, point, away, 18, 0.25, 0.10)
		elif kind == "knife":
			_burst(holder, point, away, 6, 0.10, 0.06)
		else:
			_burst(holder, point, away, 7, 0.04, 0.05)
	_queue_rebuild(holder)

# Only the first hits are written to the log, to find problems.
func _log(text):
	if logged < 60:
		logged += 1
		print("[WindowGlass] ", text, " breakable=", breakable)

func _shatter(state):
	if state[4] != "":
		_rest(state)
		return
	state[0] = 5
	state[1] = randi() % shapes["5"].size()
	state[2] = randf() < 0.5
	state[3].clear()

# Explosions break whole panes by several stages.
func _damage(holder, steps, source):
	if not is_instance_valid(holder):
		return
	var state = states[holder.get_meta("key")]
	if state[0] >= 5:
		return
	if state[4] != "":
		# Low glass never grows back higher up: it keeps its shape and side.
		if state[4].begins_with("low") and state[0] < 4 and steps < 2:
			state[4] = "lowrim"
			state[0] = 4
		else:
			_rest(state)
	else:
		state[0] = mini(state[0] + steps, 5)
		state[1] = randi() % shapes[str(state[0])].size()
		state[2] = randf() < 0.5
		if state[0] >= 5:
			state[3].clear()
	_spill(holder, _away(holder, source), 8)
	_queue_rebuild(holder)

func _queue_rebuild(holder):
	if not queue.has(holder):
		queue.append(holder)

# Broken panes are rebuilt a few at a time, so many hits do not stall a frame.
func _process(_delta):
	if queue.is_empty():
		return
	var deadline = Time.get_ticks_usec() + FRAME_BUDGET
	var waiting = []
	while not queue.is_empty() and Time.get_ticks_usec() < deadline:
		var holder = queue.pop_front()
		if not is_instance_valid(holder) or not holder.is_inside_tree():
			continue
		# Automatic fire: one rebuild per pane in a tenth of a second.
		if Time.get_ticks_msec() - holder.get_meta("built", -1000) < 90:
			waiting.append(holder)
			continue
		if not _apply_holes(holder, deadline):
			waiting.append(holder)
			break
		var state = states[holder.get_meta("key")]
		var cache = _cache(holder)
		# When too little is left around the holes, the rest falls out.
		if state[0] < 5 and not state[3].is_empty() and _total_area(cache.pieces) < cache.area * 0.4:
			_shatter(state)
			_apply_holes(holder, 0)
			_spill(holder, holder.get_meta("away", Vector3.ZERO), 14)
		_build(holder)
		holder.set_meta("built", Time.get_ticks_msec())
		_play_break(holder)
	queue.append_array(waiting)

func _explosion(explosion):
	if not breakable:
		return
	await get_tree().physics_frame
	if not is_instance_valid(explosion):
		return
	var origin = explosion.global_position
	holders = holders.filter(func(h): return is_instance_valid(h) and h.is_inside_tree())
	var glass = []
	for h in holders:
		var b = _body(h)
		if b != null:
			glass.append(b.get_rid())
	var space = get_viewport().world_3d.direct_space_state
	var hits = []
	for h in holders:
		var center = _center(h)
		var distance = origin.distance_to(center)
		if distance > 11.0:
			continue
		var query = PhysicsRayQueryParameters3D.create(origin, center, 1, glass)
		var result = space.intersect_ray(query)
		var blocked = not result.is_empty() and result.position.distance_to(center) > 0.35
		var steps = 0
		if blocked:
			steps = 1 if distance < 4.0 else 0
		elif distance < 4.0:
			steps = 5
		elif distance < 7.0:
			steps = 3
		else:
			steps = 1
		if steps > 0:
			hits.append([h, steps])
	for hit in hits:
		_damage(hit[0], hit[1], origin)

func _make_shard_meshes():
	var material = StandardMaterial3D.new()
	material.albedo_color = Color(0.75, 0.88, 0.85, 0.45)
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	material.roughness = 0.05
	material.metallic = 0.4
	var rng = RandomNumberGenerator.new()
	rng.seed = 5
	for i in 6:
		var verts = PackedVector3Array()
		for k in 3:
			var offset = Vector2.from_angle(k * TAU / 3.0 + rng.randf_range(-0.6, 0.6)) * rng.randf_range(0.25, 0.7)
			verts.append(Vector3(offset.x, offset.y, 0.0))
		var instance = _mesh_instance(verts, PackedVector2Array([Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN]), Vector3(0, 0, 1), material)
		shard_meshes.append([instance.mesh, material])
		instance.free()

func _normal(holder):
	var pane = holder.get_meta("pane")
	var local = Vector3(0, 0, 1) if pane[0] == "x" else Vector3(1, 0, 0)
	return (holder.global_transform.basis * local).normalized()

# Where hits come from: the player's eyes.
func _eye(fallback):
	var camera = get_viewport().get_camera_3d()
	return camera.global_position if camera != null else fallback

# The side of the pane facing away from the source of a hit.
func _away(holder, source):
	var normal = _normal(holder)
	return -normal if normal.dot(source - _center(holder)) > 0.0 else normal

# Pieces thrown out around one hit.
func _burst(holder, point, away, count, spread, size):
	if not falling:
		return
	# Shotgun pellets: no more than a handful of new pieces per pane at once.
	var now = Time.get_ticks_msec()
	if now - holder.get_meta("burst_time", -1000) > 80:
		holder.set_meta("burst_time", now)
		holder.set_meta("burst_count", 0)
	var made = holder.get_meta("burst_count", 0)
	count = mini(count, 20 - made)
	holder.set_meta("burst_count", made + count)
	var pane = holder.get_meta("pane")
	var limit = _size(pane)
	for i in count:
		var offset = Vector2.from_angle(randf() * TAU) * randf() * spread
		var spot = (point + offset).clamp(Vector2.ZERO, limit)
		_spawn_shard(holder, _local(pane, spot), away, offset, size * randf_range(0.5, 1.3))

# Pieces from all over a pane that falls apart.
func _spill(holder, away, count):
	if not falling:
		return
	if away == Vector3.ZERO:
		away = _normal(holder)
	var pane = holder.get_meta("pane")
	var limit = _size(pane)
	for i in count:
		var spot = Vector2(randf() * limit.x, randf() * limit.y)
		_spawn_shard(holder, _local(pane, spot), away, Vector2.ZERO, randf_range(0.05, 0.15))

func _spawn_shard(holder, local, away, offset, size):
	while shards.size() >= MAX_SHARDS:
		var oldest = shards.pop_front()
		if is_instance_valid(oldest.node):
			oldest.node.queue_free()
	var kind = shard_meshes[randi() % shard_meshes.size()]
	var node = MeshInstance3D.new()
	node.mesh = kind[0]
	node.material_override = kind[1]
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	node.top_level = true
	# Child of the building's glass, so it is gone with the map.
	holder.get_parent().add_child(node)
	var turn = Basis.from_euler(Vector3(randf() * TAU, randf() * TAU, randf() * TAU))
	var side = away if randf() < 0.8 else -away
	var position = holder.global_transform * local + side * 0.03
	node.global_transform = Transform3D(turn.scaled(Vector3.ONE * size), position)
	var velocity = side * randf_range(0.3, 1.8)
	velocity += Vector3(randf_range(-0.6, 0.6), randf_range(-0.2, 1.0), randf_range(-0.6, 0.6))
	var axis = Vector3(randf_range(-1, 1), randf_range(-1, 1), randf_range(-1, 1)).normalized()
	if axis == Vector3.ZERO:
		axis = Vector3.UP
	shards.append({"node": node, "velocity": velocity, "axis": axis, "spin": randf_range(3.0, 12.0), "size": size, "age": 0.0, "resting": false})

# Pieces fall until they land on something, and vanish after SHARD_LIFE.
func _physics_process(delta):
	if not grenades.is_empty():
		_grenade_flight()
	if shards.is_empty():
		return
	var space = get_viewport().world_3d.direct_space_state
	var alive = []
	for shard in shards:
		if not is_instance_valid(shard.node):
			continue
		shard.age += delta
		if shard.age >= SHARD_LIFE:
			shard.node.queue_free()
			continue
		alive.append(shard)
		if shard.resting:
			continue
		var node = shard.node
		shard.velocity.y -= 9.8 * delta
		var from = node.global_position
		var to = from + shard.velocity * delta
		var query = PhysicsRayQueryParameters3D.create(from, to, 1)
		var hit = space.intersect_ray(query)
		# Pieces pass through window glass and characters.
		if hit.is_empty() or hit.collider.has_meta("holder") or hit.collider is CharacterBody3D:
			node.global_position = to
			node.rotate(shard.axis, shard.spin * delta)
		elif hit.normal.y > 0.5:
			# Landed: lie flat on the surface.
			var flat = Basis(Quaternion(Vector3(0, 0, 1), hit.normal.normalized()))
			flat = flat * Basis(Vector3(0, 0, 1), randf() * TAU)
			node.global_transform = Transform3D(flat.scaled(Vector3.ONE * shard.size), hit.position + hit.normal * 0.004)
			shard.resting = true
		else:
			# A wall: glance off it and keep falling.
			shard.velocity = shard.velocity.bounce(hit.normal) * 0.25
			node.global_position = hit.position + hit.normal * 0.01
	shards = alive

func _body(holder):
	if holder.has_meta("body"):
		return holder.get_meta("body")
	return null

func _center(holder):
	var pane = holder.get_meta("pane")
	var along = (pane[2] + pane[3]) * 0.5
	var y = (pane[4] + pane[5]) * 0.5
	var local = Vector3(along, y, pane[1]) if pane[0] == "x" else Vector3(pane[1], y, along)
	return holder.global_transform * local

func _load_sounds():
	for i in 3:
		var stream = AudioStreamWAV.new()
		stream.format = AudioStreamWAV.FORMAT_16_BITS
		stream.mix_rate = 44100
		stream.data = FileAccess.get_file_as_bytes(DIR + "break_%d.pcm" % i)
		sounds.append(stream)

func _play_break(holder):
	# No pile of sounds on one pane or from a whole wall breaking at once.
	var now = Time.get_ticks_msec()
	if volume <= 0 or playing >= 5 or now - holder.get_meta("sounded", -1000) < 150:
		return
	holder.set_meta("sounded", now)
	playing += 1
	var player = AudioStreamPlayer3D.new()
	player.stream = sounds[randi() % sounds.size()]
	player.volume_db = linear_to_db(volume / 100.0)
	player.unit_size = 8.0
	player.max_distance = 60.0
	player.pitch_scale = randf_range(0.92, 1.08)
	holder.add_child(player)
	player.global_position = _center(holder)
	player.finished.connect(player.queue_free)
	player.tree_exited.connect(func(): playing -= 1)
	player.play()

func _material(key):
	if materials.has(key):
		return materials[key]
	var image = Image.new()
	image.load_png_from_buffer(FileAccess.get_file_as_bytes(DIR + key + ".png"))
	image.generate_mipmaps()
	var m = StandardMaterial3D.new()
	m.albedo_texture = ImageTexture.create_from_image(image)
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.cull_mode = BaseMaterial3D.CULL_DISABLED
	m.roughness = 0.08
	m.metallic = 0.05
	if key.begins_with("crack"):
		m.texture_repeat = false
		m.render_priority = 1
	materials[key] = m
	return m

func _setup_mcm():
	if not ResourceLoader.exists(MCM_PATH):
		return
	var helpers = load(MCM_PATH)
	var config = ConfigFile.new()
	for i in NAMES.size():
		config.set_value("Int", "weight%d" % i, {
			"name": "%d: %s" % [i, NAMES[i]],
			"tooltip": "Relative chance. Applied on the next map load.",
			"default": weights[i], "value": weights[i],
			"minRange": 0, "maxRange": 100, "menu_pos": i + 1})
	config.set_value("Int", "damaged_bullet", {
		"name": "Bullet holes on damaged glass (%)",
		"tooltip": "Chance that damaged glass (1-4 and 8-13) also has old bullet holes. Applied after restarting the game.",
		"default": 25, "value": 25,
		"minRange": 0, "maxRange": 100, "menu_pos": 15})
	config.set_value("Int", "damaged_knife", {
		"name": "Knife stabs on damaged glass (%)",
		"tooltip": "Chance that damaged glass (1-4 and 8-13) also has old knife stabs. Applied after restarting the game.",
		"default": 15, "value": 15,
		"minRange": 0, "maxRange": 100, "menu_pos": 16})
	config.set_value("Bool", "glass_collision", {
		"name": "Glass collision",
		"tooltip": "Remaining glass blocks movement and bullets. Applied on the next map load.",
		"default": true, "value": true, "menu_pos": 20})
	config.set_value("Bool", "glass_breakable", {
		"name": "Breakable glass",
		"tooltip": "Bullets, knives and grenades break the glass. Hits need glass collision.",
		"default": true, "value": true, "menu_pos": 21})
	config.set_value("Int", "volume", {
		"name": "Break sound volume",
		"tooltip": "0 turns the sound off.",
		"default": 80, "value": 80,
		"minRange": 0, "maxRange": 100, "menu_pos": 22})
	config.set_value("Bool", "shards", {
		"name": "Falling shards",
		"tooltip": "Broken glass drops pieces. They vanish after 10 seconds.",
		"default": true, "value": true, "menu_pos": 23})
	var path = CONFIG_DIR + "/config.ini"
	if not FileAccess.file_exists(path):
		DirAccess.make_dir_recursive_absolute(CONFIG_DIR)
		config.save(path)
	else:
		helpers.CheckConfigurationHasUpdated(MOD_ID, config, path)
		config.load(path)
		# Up to 0.17.1 these two could end up switched off without the player
		# doing it. They have new names now, so they start switched on.
		var dropped = false
		for old in ["collision", "breakable"]:
			if config.has_section_key("Bool", old):
				config.erase_section_key("Bool", old)
				dropped = true
		if dropped:
			config.save(path)
	_apply(config)
	helpers.RegisterConfiguration(MOD_ID, "Window Glass", CONFIG_DIR, "Glass for building windows", {"config.ini": _on_config})

func _on_config(config: ConfigFile):
	_apply(config)

func _apply(config):
	for i in NAMES.size():
		var entry = config.get_value("Int", "weight%d" % i, null)
		if entry != null:
			weights[i] = int(entry["value"])
	var db = config.get_value("Int", "damaged_bullet", null)
	if db != null:
		damaged_bullet = int(db["value"])
	var dk = config.get_value("Int", "damaged_knife", null)
	if dk != null:
		damaged_knife = int(dk["value"])
	var c = config.get_value("Bool", "glass_collision", null)
	if c != null:
		collision_enabled = bool(c["value"])
	var b = config.get_value("Bool", "glass_breakable", null)
	if b != null:
		breakable = bool(b["value"])
	var f = config.get_value("Bool", "shards", null)
	if f != null:
		falling = bool(f["value"])
	var v = config.get_value("Int", "volume", null)
	if v != null:
		volume = int(v["value"])
