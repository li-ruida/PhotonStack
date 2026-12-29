"""Called from Swift to exercise both implementations on the very same package."""
from pathlib import Path
import sys
from test_worker import Worker, light
from project import Project
import journal
import edit_jobs
import edit_replay
import layers_jobs


def main():
    action, executable, directory = sys.argv[1:]
    worker = Worker(executable)
    root = Path(directory)
    package = root / "深空.photonstack"
    if action == "create":
        inputs = [root / f"曝光 {i}.fit" for i in range(6)]
        for i, path in enumerate(inputs):
            light(path, i)
        project = Project(inputs)
        values = {**worker.defaults, "registration.mode": "none", "selection.measure-stars": "off",
                  "selection.apply": "off", "selection.sample-side": "32",
                  "selection.overrides": "reject,auto,keep,auto,auto,auto",
                  "develop.enabled": "on", "develop.stellar-balance": "off"}
        report = worker.run("stack", values, project.inputs, root / "run", "cpu", lambda _: None)
        project.add_run(report, root / "run")
        edited = edit_jobs.submit(worker, report["master"], root / "run" / "crop.fits", "crop",
                                  {"x": "1", "y": "2", "width": "48", "height": "32"})
        project.add_result([edited.path], edited.label, parameters={"singleImageOperation": "crop", **edited.values})
        # A pass-through starless frame permits exact neutral reconstruction.
        layers = layers_jobs.split(worker, root / "split", report["master"], report["master"])
        project.add_result([layers.path, *layers.companions], layers.label)
        project.save(package, values, report, 2)
    elif action == "update":
        project = Project.open(package)
        assert len(journal.history(package)) == 2
        assert project.data["layers"][0]["opacity"] == 0.3125
        assert project.data["editGraph"]["operations"][1]["parameters"]["source"] == "swift"
        assert {item.path.name for item in project.products.values()} >= {"stack-linear.fits", "developed.tiff"}
        files = {item.path.name: item.checked() for item in project.products.values()}
        crop = next(a for a in project.data["artifacts"] if a.get("parameters", {}).get("singleImageOperation") == "crop")
        assert crop["parameters"]["width"] == "48" and files["crop.fits"].is_file()
        rebuilt = layers_jobs.render(worker, root / "replay", files["layers.txt"].parent, {})
        assert rebuilt.path.read_bytes() == files["stack-linear.fits"].read_bytes()
        history = edit_replay.History(project)
        recipe = history.plan(history.targets[-1][1])
        assert [s.enabled for s in recipe.steps] == [True, False, True]
        image = files["developed.tiff"]
        assert history.resolve(recipe) == image and recipe.anchor
        destination = root / "重放.tiff"
        params = edit_replay.render(worker, recipe, image, destination)
        worker.query("denoise", "--input", image, "--output", root / "clean.tiff",
                     "--amount", "0.28", "--chroma-amount", "0.45", "--radius", "2")
        worker.query("curves", "--input", root / "clean.tiff", "--output", root / "expected.tiff",
                     "--points", "0:0,0.5:0.7,1:1", "--channel", "rgb")
        assert destination.read_bytes() == (root / "expected.tiff").read_bytes()
        project.add_result([destination], "编辑重放", parameters=params)
        values = project.settings(worker.defaults)
        assert values["selection.overrides"] == "reject,auto,keep,auto,auto,auto"
        values["develop.saturation"] = "0.8123456789012345"
        worker.validate(values, project.inputs)
        project.save(package, values)
    else:
        raise AssertionError(action)


if __name__ == "__main__":
    main()
