@tool
@icon("../../icons/cache.svg")
class_name ProtonScatterCache
extends Node

# ProtonScatterCacheNode
#
# Saves the transforms created by ProtonScatter nodes in an external resource
# and restore them when loading the scene.
#
# Use this node when you don't want to wait for scatter nodes to fully rebuild
# at start.
# You can also enable "Show output in tree" to get the same effect, but the
# cache makes it much more VCS friendly, and doesn't clutter your scene tree.

const DEFAULT_CACHE_FOLDER: String = "res://addons/proton_scatter/cache/"

const ProtonScatterTransformList: GDScript = preload("../common/transform_list.gd")


signal cache_restored
signal cache_load_threaded_finished


@export_file("*.res", "*.tres") var cache_file: String = "":
	set(val):
		cache_file = val
		if is_inside_tree():
			update_configuration_warnings()


## Determines whether the cache should be automatically updated when the scene is saved.
## If this is set to off, you will need to manually use the Update Cache button to ensure the
## cache is up-to-date.
@export var auto_rebuild_cache_when_saving: bool = true

@export_group("Debug", "dbg_")

## This parameter is primarily intended for debugging purposes, as saving/loading
## large cache files on the main thread will cause the editor to become unresponsive.
@export var dbg_disable_thread: bool = false

# The resource where transforms are actually stored
var _local_cache: ProtonScatterCacheResource
var _scene_root: Node
var _scatter_nodes: Dictionary # Key: ProtonScatter, Value: cached version
var _local_cache_changed: bool = false
var _save_thread: Thread = Thread.new()


func _ready() -> void:
	set_process(false)
	if not is_inside_tree():
		return

	_scene_root = _get_local_scene_root(self)

	# Check if cache_file is empty, indicating the default case
	if cache_file.is_empty():
		if Engine.is_editor_hint():
			# Ensure the cache folder exists
			_ensure_cache_folder_exists()
		else:
			printerr("ProtonScatter error: You loaded a ScatterCache node with an empty cache file attribute.
								ProtonScatter cannot set a default value outside of the editor.
								Please open the scene in the editor and set a default value.")
			return

		# Retrieve the scene name to create a unique recognizable name
		var scene_path: String = _scene_root.get_scene_file_path()
		var scene_name: String

		# If the scene path is not available, set a random name
		if scene_path.is_empty():
			scene_name = str(randi())
		else:
			# Use the base name of the scene file and append a hash to avoid collisions
			scene_name = scene_path.get_file().get_basename()
			scene_name += "_" + str(scene_path.hash())

		# Set the cache path to the cache folder, incorporating the scene name
		cache_file = DEFAULT_CACHE_FOLDER.get_basename().path_join(scene_name + "_scatter_cache.res")
		return

	restore_cache()


## Process will only run when there is something to load in a thread, otherwise it's disabled.
func _process(_delta: float) -> void:
	match ResourceLoader.load_threaded_get_status(cache_file):
		ResourceLoader.ThreadLoadStatus.THREAD_LOAD_IN_PROGRESS:
			return
		ResourceLoader.ThreadLoadStatus.THREAD_LOAD_INVALID_RESOURCE, \
		ResourceLoader.ThreadLoadStatus.THREAD_LOAD_FAILED, \
		ResourceLoader.ThreadLoadStatus.THREAD_LOAD_LOADED:
			set_process(false)
			cache_load_threaded_finished.emit()


func _get_configuration_warnings() -> PackedStringArray:
	var warnings: PackedStringArray = PackedStringArray()
	if cache_file.is_empty():
		warnings.push_back("No path set for the cache file. Select where to store the cache in the inspector.")

	if not can_process():
		warnings.push_back("Process mode is disabled. Threaded loading will not work.")

	return warnings


func _notification(what: int) -> void:
	if what == NOTIFICATION_EDITOR_PRE_SAVE and auto_rebuild_cache_when_saving:
		update_cache()


func clear_cache() -> void:
	if cache_file.is_empty():
		printerr("Cache file path is empty.")
		return

	_scatter_nodes.clear()

	if not _local_cache:
		_local_cache = ProtonScatterCacheResource.new()

	_local_cache.clear()
	_local_cache_changed = false
	_request_save()


func update_cache() -> void:
	if cache_file.is_empty():
		printerr("Cache file path is empty.")
		return

	_purge_outdated_nodes()
	_discover_scatter_nodes(_scene_root)

	if not _local_cache:
		_local_cache = ProtonScatterCacheResource.new()

	for s in _scatter_nodes.keys():
		if not is_instance_valid(s):
			continue

		# Ignore this node if its cache is already up to date
		var cached_version: int = _scatter_nodes[s]
		if s.build_version == cached_version:
			continue

		# If transforms are not available, try to rebuild once.
		if not s.transforms:
			s.rebuild.call_deferred()
			await s.build_completed

		if not is_instance_valid(s) or not s.transforms:
			continue # Move on to the next if still no results.

		# Store the transforms in the cache.
		_local_cache.store(_scene_root.get_path_to(s), s.transforms.list)
		_scatter_nodes[s] = s.build_version
		_local_cache_changed = true

	# Only save the cache on disk if there's something new to save
	if not _local_cache_changed:
		return

	_request_save()
	_local_cache_changed = false


func restore_cache() -> void:
	# Load the cache file if it exists
	if not ResourceLoader.exists(cache_file):
		printerr("Could not find cache file ", cache_file)
		return

	if is_inside_tree():
		if dbg_disable_thread:
			_load_cache()
		else:
			await _load_cache_threaded()
	else:
		_local_cache = load(cache_file)

	if not _local_cache:
		printerr("Could not load cache: ", cache_file)
		return

	_scatter_nodes.clear()
	_discover_scatter_nodes(_scene_root)

	for s: ProtonScatter in _scatter_nodes:
		if s.force_rebuild_on_load:
			continue # Ignore the cache if the scatter node is about to rebuild anyway.

		# Send the cached transforms to the scatter node.
		var transforms: ProtonScatterTransformList = ProtonScatterTransformList.new()
		transforms.list = _local_cache.get_transforms(_scene_root.get_path_to(s))
		s._perform_sanity_check()
		s._on_transforms_ready(transforms)
		s.build_version = 0
		_scatter_nodes[s] = 0

	cache_restored.emit()


func enable_for_all_nodes() -> void:
	_purge_outdated_nodes()
	_discover_scatter_nodes(_scene_root)
	for s: ProtonScatter in _scatter_nodes:
		s.force_rebuild_on_load = false


# If the node comes from an instantiated scene, returns the root of that
# instance. Returns the tree root node otherwise.
func _get_local_scene_root(node: Node) -> Node:
	if not node.scene_file_path.is_empty():
		return node

	var parent: Node = node.get_parent()
	if not parent:
		return node

	return _get_local_scene_root(parent)


func _discover_scatter_nodes(node: Node) -> void:
	if node is ProtonScatter and not _scatter_nodes.has(node):
		_scatter_nodes[node] = -1

	for c: Node in node.get_children():
		_discover_scatter_nodes(c)


# Forget the Scatter nodes that no longer exist, and remove their transforms
# from the cache.
func _purge_outdated_nodes() -> void:
	for node in _scatter_nodes.keys():
		if not is_instance_valid(node) or not _scene_root.is_ancestor_of(node):
			_scatter_nodes.erase(node)

	if not _local_cache:
		return

	# A freed node can't tell where it used to be, so look at it from the other
	# side: drop every cached path that no longer leads to a Scatter node.
	for path: String in _local_cache.data.keys():
		if not _scene_root.get_node_or_null(path) is ProtonScatter:
			_local_cache.erase(path)
			_local_cache_changed = true


func _ensure_cache_folder_exists() -> void:
	if not DirAccess.dir_exists_absolute(DEFAULT_CACHE_FOLDER):
		DirAccess.make_dir_recursive_absolute(DEFAULT_CACHE_FOLDER)


func _load_cache() -> void:
	_local_cache = ResourceLoader.load(cache_file)


func _load_cache_threaded() -> void:
	if cache_file.is_empty():
		printerr("Cache file path is empty.")
		return
	ResourceLoader.load_threaded_request(cache_file)
	set_process(true)
	await cache_load_threaded_finished
	_local_cache = ResourceLoader.load_threaded_get(cache_file)


# Saves the cache on disk, in a thread unless dbg_disable_thread is on.
func _request_save() -> void:
	if dbg_disable_thread:
		save_cache()
		return

	# Wait for the previous save instead of skipping this one, otherwise the
	# file on disk ends up older than the cache in memory.
	if _save_thread.is_started():
		_save_thread.wait_to_finish()

	# Save a copy, the cache can be modified again while the thread is running.
	_save_thread.start(save_cache.bind(_local_cache.duplicate(true)))


func save_cache(resource: ProtonScatterCacheResource = null) -> void:
	if not resource:
		resource = _local_cache

	var err: Error = ResourceSaver.save(resource, cache_file)
	if err != OK:
		printerr("ProtonScatter error: Failed to save the cache file. Code: ", err)


func _exit_tree() -> void:
	if _save_thread.is_started():
		_save_thread.wait_to_finish()
