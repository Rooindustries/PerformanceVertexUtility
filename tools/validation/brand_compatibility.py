import os, runpy; runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'vm_guard.py'))
def measurement_input(data):
    if not isinstance(data.get("trials"), list):
        return data
    return {**data, "trials": [
        {**trial, "controller": "roo-industries" if trial.get("controller") == "roo" else trial.get("controller")}
        for trial in data.get("trials", [])
    ]}
