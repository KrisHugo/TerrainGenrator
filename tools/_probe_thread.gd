extends SceneTree
func _initialize():
 for m in WorkerThreadPool.get_method_list():
  if str(m.name).contains("task"): print(m.name)
 quit()
