class_name SCIPath
extends RefCounted
## SCI01 AvoidPath: walking around polygons. Argument forms and the result
## format follow ScummVM engines/sci/engine/kpathing.cpp; the search itself is
## simpler than ScummVM's port of Sierra's: the shortest path through polygon
## corners (a visibility graph and Dijkstra), with no smoothing of its own.
##
## A polygon is an object with `points` (address of x, y word pairs), `size`
## (number of points) and `type`: 0 total access (ignored), 1 nearest access
## and 2 barred access (can't be entered; a destination inside one is moved to
## its nearest edge), 3 contained access (the walkable area; can't be left).

const POLY_LAST_POINT = 0x7777
const TOTAL_ACCESS = 0
const NEAREST_ACCESS = 1
const BARRED_ACCESS = 2
const CONTAINED_ACCESS = 3
const OUTSIDE = 0
const ON_EDGE = 1
const INSIDE = 2

var vm: SCIVM

func _init(machine: SCIVM) -> void:
	vm = machine

static func _s(v: int) -> int:
	return v - 0x10000 if v >= 0x8000 else v

## AvoidPath(x, y, polygon): is the point in the polygon (edges count)?
## AvoidPath(x1, y1, x2, y2, polygon list[, ?, opt]): a path, as an array of
## points ending with 7777h, 7777h
func kAvoidPath(a: Array) -> int:
	if a.size() == 3:
		var poly = _read_polygon(a[2])
		if poly.is_empty():
			return 0
		return 1 if _contains(poly.pts, Vector2i(_s(a[0]), _s(a[1]))) != OUTSIDE else 0
	if a.size() < 5:
		printerr("[SCI] AvoidPath with %d arguments" % a.size())
		return 0
	var start = Vector2i(_s(a[0]), _s(a[1]))
	var end = Vector2i(_s(a[2]), _s(a[3]))
	var polys = _read_polygons(a[4])
	return _write_path(find_path(start, end, polys))

## The polygons of a list object (its `elements`), skipping total access ones
func _read_polygons(list_obj: int) -> Array:
	var out = []
	if list_obj == 0 or not vm.is_object(list_obj):
		return out
	var s_elements = vm.sel.get("elements", -1)
	if s_elements < 0:
		return out
	var l = vm.get_prop(list_obj, s_elements)
	var node = vm.rw(l) if l else 0
	var guard = 0
	while node and guard < 256:
		var poly = _read_polygon(vm.rw(node + 6))
		if not poly.is_empty() and poly.type != TOTAL_ACCESS:
			out.append(poly)
		node = vm.rw(node + 2)
		guard += 1
	return out

func _read_polygon(obj: int) -> Dictionary:
	if obj == 0 or not vm.is_object(obj):
		return {}
	var s_points = vm.sel.get("points", -1)
	var s_size = vm.sel.get("size", -1)
	var s_type = vm.sel.get("type", -1)
	if s_points < 0 or s_size < 0:
		return {}
	var addr = vm.get_prop(obj, s_points)
	var n = vm.get_prop(obj, s_size)
	if addr == 0 or n < 3 or addr + n * 4 > SCIVM.HEAP_END:
		return {}
	var pts: Array[Vector2i] = []
	for i in n:
		pts.append(Vector2i(_s(vm.rw(addr + i * 4)), _s(vm.rw(addr + i * 4 + 2))))
	return {"pts": pts, "type": vm.get_prop(obj, s_type) if s_type >= 0 else BARRED_ACCESS}

func _write_path(path: Array) -> int:
	var mem = vm.alloc((path.size() + 1) * 4)
	if mem == 0:
		return 0
	for i in path.size():
		vm.ww(mem + i * 4, path[i].x)
		vm.ww(mem + i * 4 + 2, path[i].y)
	vm.ww(mem + path.size() * 4, POLY_LAST_POINT)
	vm.ww(mem + path.size() * 4 + 2, POLY_LAST_POINT)
	return mem

## The points from start to end around the polygons. A start inside a
## polygon it may not be in leaves it by the nearest edge (the start stays the
## first point); an unreachable end gives [start, start], as ScummVM.
static func find_path(start: Vector2i, end: Vector2i, polys: Array) -> Array:
	var prefix = []
	for poly in polys:
		if _blocked(poly, start):
			prefix.append(start)
			start = _leave(poly, start)
		if _blocked(poly, end):
			end = _leave(poly, end)
	if start == end:
		return prefix + [start, end]
	var nodes: Array[Vector2i] = [start, end]
	for poly in polys:
		nodes.append_array(poly.pts)
	var n = nodes.size()
	var dist := PackedFloat64Array()
	dist.resize(n)
	dist.fill(INF)
	var prev := PackedInt32Array()
	prev.resize(n)
	prev.fill(-1)
	var done := PackedByteArray()
	done.resize(n)
	dist[0] = 0.0
	while true:
		var u = -1
		var best = INF
		for i in n:
			if not done[i] and dist[i] < best:
				best = dist[i]
				u = i
		if u < 0 or u == 1:
			break
		done[u] = 1
		for v in n:
			if done[v] or nodes[v] == nodes[u]:
				continue
			var d = dist[u] + Vector2(nodes[u]).distance_to(Vector2(nodes[v]))
			if d < dist[v] and _visible(nodes[u], nodes[v], polys):
				dist[v] = d
				prev[v] = u
	if prev[1] < 0:
		return prefix + [start, start]
	var path = []
	var i = 1
	while i >= 0:
		path.push_front(nodes[i])
		i = prev[i]
	return prefix + path

## The nearest pixel to p where this polygon allows standing
static func _leave(poly: Dictionary, p: Vector2i) -> Vector2i:
	var q = _nearest_edge_point(poly.pts, p)
	if not _blocked(poly, q):
		return q
	for r in range(1, 3):
		for dy in range(-r, r + 1):
			for dx in range(-r, r + 1):
				if not _blocked(poly, q + Vector2i(dx, dy)):
					return q + Vector2i(dx, dy)
	return q

## May an actor stand at p, as far as this polygon goes?
static func _blocked(poly: Dictionary, p: Vector2i) -> bool:
	var c = _contains(poly.pts, p)
	if poly.type == CONTAINED_ACCESS:
		return c == OUTSIDE
	return c == INSIDE

## Can a straight walk go from a to b? It may run along edges and touch
## corners, but not cross an edge or pass through a forbidden area.
static func _visible(a: Vector2i, b: Vector2i, polys: Array) -> bool:
	for poly in polys:
		var pts: Array = poly.pts
		var m = pts.size()
		for i in m:
			if _crosses(a, b, pts[i], pts[(i + 1) % m]):
				return false
		for t in [0.25, 0.5, 0.75]:
			var p = Vector2(a).lerp(Vector2(b), t)
			var c = _contains_f(pts, p)
			if poly.type == CONTAINED_ACCESS:
				if c == OUTSIDE:
					return false
			elif c == INSIDE:
				return false
	return true

static func _orient(a: Vector2i, b: Vector2i, c: Vector2i) -> int:
	return signi((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x))

## Do segments ab and cd cross at a point inside both?
static func _crosses(a: Vector2i, b: Vector2i, c: Vector2i, d: Vector2i) -> bool:
	var o1 = _orient(a, b, c)
	var o2 = _orient(a, b, d)
	var o3 = _orient(c, d, a)
	var o4 = _orient(c, d, b)
	return o1 * o2 < 0 and o3 * o4 < 0

static func _contains(pts: Array, p: Vector2i) -> int:
	return _contains_f(pts, Vector2(p))

## OUTSIDE, ON_EDGE or INSIDE (even-odd rule)
static func _contains_f(pts: Array, p: Vector2) -> int:
	var inside = false
	var m = pts.size()
	for i in m:
		var a = Vector2(pts[i])
		var b = Vector2(pts[(i + 1) % m])
		if Geometry2D.get_closest_point_to_segment(p, a, b).distance_squared_to(p) < 0.01:
			return ON_EDGE
		if (a.y > p.y) != (b.y > p.y):
			var x = a.x + (p.y - a.y) * (b.x - a.x) / (b.y - a.y)
			if p.x < x:
				inside = not inside
	return INSIDE if inside else OUTSIDE

## The point on the polygon's edges nearest to p, in whole pixels
static func _nearest_edge_point(pts: Array, p: Vector2i) -> Vector2i:
	var best = Vector2(p)
	var best_d = INF
	var m = pts.size()
	for i in m:
		var q = Geometry2D.get_closest_point_to_segment(Vector2(p), Vector2(pts[i]), Vector2(pts[(i + 1) % m]))
		var d = q.distance_squared_to(Vector2(p))
		if d < best_d:
			best_d = d
			best = q
	return Vector2i(roundi(best.x), roundi(best.y))
