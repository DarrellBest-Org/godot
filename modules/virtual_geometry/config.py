def can_build(env, platform):
    # Cluster building uses meshoptimizer's clusterizer, partitioner and simplifier.
    env.module_add_dependencies("virtual_geometry", ["meshoptimizer"])
    return not env["disable_3d"]


def configure(env):
    pass


def get_doc_classes():
    return [
        "VirtualMesh",
        "VirtualMeshInstance3D",
        "VirtualMeshPages",
        "VirtualMultiMeshInstance3D",
    ]


def get_doc_path():
    return "doc_classes"
