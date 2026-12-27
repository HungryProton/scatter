extends SceneTree

const MODIFIERS := "res://addons/proton_scatter/src/modifiers/"
const Domain = preload("res://addons/proton_scatter/src/common/domain.gd")
const TransformList = preload("res://addons/proton_scatter/src/common/transform_list.gd")

var _passed := 0
var _failed := 0

func _initialize() -> void:
	call_deferred("_test")


func _check(condition: bool, label: String) -> void:
	if condition:
		_passed += 1
		print("PASS ", label)
	else:
		_failed += 1
		printerr("FAIL ", label)


func _test() -> void:
	for name in ["create_inside_grid", "create_inside_poisson", "relax", "create_inside_random"]:
		var script = load(MODIFIERS + name + ".gd")
		var modifier = script.new()
		var expected_default = name != "create_inside_random"
		_check(modifier.restrict_height == expected_default, "%s constructor default" % name)
		for value in [true, false]:
			modifier.restrict_height = value
			_check(modifier.get_copy().restrict_height == value, "%s copy %s" % [name, value])
			for ext in ["tres", "res"]:
				var path = "user://scatter_%s_%s.%s" % [name, value, ext]
				_check(ResourceSaver.save(modifier, path) == OK, "%s save" % path)
				var reloaded = ResourceLoader.load(path, "Resource", ResourceLoader.CACHE_MODE_IGNORE_DEEP)
				_check(reloaded.restrict_height == value, "%s reload %s" % [path, value])
				DirAccess.remove_absolute(path)

	var scene = load("res://addons/proton_scatter/demos/showcase.tscn").instantiate()
	var mushrooms = scene.get_node("Mushrooms")
	var grid = mushrooms.modifier_stack.stack[0]
	_check(grid.restrict_height, "existing showcase defaults to restricted")

	# Calculate actual modifier output in a test node tree using the original
	# Mushrooms domain shapes, without running the unrelated showcase renderers.
	var test_scatter = ProtonScatter.new()
	test_scatter.force_rebuild_on_load = false
	for child in mushrooms.get_children():
		if child is ProtonScatterShape:
			test_scatter.add_child(child.duplicate())
	root.add_child(test_scatter)
	var domain = Domain.new()
	domain.discover_shapes(test_scatter)
	var count_by_value := {}
	for value in [true, false]:
		grid.restrict_height = value
		var packed = PackedScene.new()
		_check(packed.pack(scene) == OK, "showcase pack %s" % value)
		var path = "user://scatter_restrict_height_%s.tscn" % str(value)
		_check(ResourceSaver.save(packed, path) == OK, "showcase save %s" % value)
		var reloaded = ResourceLoader.load(path, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE_DEEP).instantiate()
		var loaded_grid = reloaded.get_node("Mushrooms").modifier_stack.stack[0]
		_check(loaded_grid.restrict_height == value, "showcase reload %s" % value)
		var transforms = TransformList.new()
		await loaded_grid.process_transforms(transforms, domain, 42)
		count_by_value[value] = transforms.size()
		print("Grid expected restriction=", value, " actual=", loaded_grid.restrict_height, " transforms=", transforms.size())
		reloaded.free()
		DirAccess.remove_absolute(path)
	_check(count_by_value[false] > count_by_value[true], "unrestricted grid generates more points in volume")
	test_scatter.free()
	scene.free()
	print("TOTAL passed=", _passed, " failed=", _failed)
	quit(0 if _failed == 0 else 1)
