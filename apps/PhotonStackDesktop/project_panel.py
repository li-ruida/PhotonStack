"""Document actions and product selection. All archive I/O runs off the Tk thread."""
from datetime import datetime
from pathlib import Path
from tkinter import Menu
from tkinter import filedialog, messagebox, ttk

import journal
import relink
from project import CALIBRATION, Project, matches_inputs, paths_in_list
from project_files import native, reference


class ProjectPanel:
    def __init__(self, app):
        self.app = app
        self.project = Project()
        self.saved = app.values_now()
        self.revisions = []
        self.names = []
        self.tool = None
        bar = ttk.Frame(app.root, padding=(12, 7, 12, 0))
        bar.pack(fill="x")
        for text, action in (("打开工程", self.open), ("保存版本", self.save),
                             ("另存工程", lambda: self.save(True)), ("重连单张", self.relink),
                             ("匹配目录", self.relink_folder)):
            button = ttk.Button(bar, text=text, command=action)
            button.pack(side="left", padx=2)
            app.buttons.append(button)
        tools = ttk.Menubutton(bar, text="处理工具")
        menu = Menu(tools, tearoff=False)
        for title, action in (("单图编辑与导出", self.edit), ("编辑历史与重放", self.replay),
                              ("批量配准", self.register), ("面板拼接", self.mosaic), ("图层与通道", self.layers),
                              ("图层合成", self.composite)):
            menu.add_command(label=title, command=action)
        tools.configure(menu=menu)
        tools.pack(side="left", padx=2)
        app.buttons.append(tools)
        self.versions = ttk.Combobox(bar, state="readonly", width=22)
        self.versions.pack(side="left", padx=4)
        self.versions.bind("<<ComboboxSelected>>", self.restore)
        self.outputs = ttk.Combobox(bar, state="readonly", width=21)
        self.outputs.pack(side="left", fill="x", expand=True, padx=4)
        self.outputs.bind("<<ComboboxSelected>>", self.view)
        app.buttons.extend((self.outputs, self.versions))
        self.refresh()

    def refresh(self, revisions=None):
        snap = self.project.snapshot
        if revisions is not None:
            self.revisions = revisions
        self.versions["values"] = [
            f'#{n}   {datetime.fromtimestamp(t):%m-%d %H:%M:%S} {"自动" if auto else "手动"}'
            for n, t, auto, _ in self.revisions]
        self.versions.set("版本历史")
        if snap:
            for i, row in enumerate(self.revisions):
                if row[0] == snap.revision:
                    self.versions.current(i)
                    break
        self.names = [key for key, p in self.project.products.items()
                      if p.path.suffix.lower() in {".fits", ".fit", ".fts", ".png", ".tiff", ".tif",
                                                  ".jpg", ".jpeg", ".heic", ".heif", ".hif"}]
        self.outputs["values"] = [f"{i + 1}   {self.project.products[key].path.name}"
                                  for i, key in enumerate(self.names)]
        self.outputs.set(f"查看处理产物   {len(self.names)}")
        self.app.root.title(f"PhotonStack   /   {self.project.data['name']}   ·   深空工作台")

    def can_replace(self):
        if self.tool and self.tool.winfo_exists():
            if self.tool.busy:
                messagebox.showinfo("PhotonStack", "请先等待处理任务完成。", parent=self.app.root)
                return False
            self.tool.close()
        if self.project.dirty or self.saved != self.app.values_now():
            return messagebox.askyesno("工程尚未保存", "放弃未保存的工程修改？处理输出仍会保存在原目录。",
                                       parent=self.app.root)
        return True

    def start(self, project, values, revisions):
        for key, value in values.items():
            self.app.values[key].set(value)
        self.app.reset_frames(project.inputs)
        self.project, self.saved = project, values
        self.refresh(revisions)
        state = project.data.get("workspaceState", {})
        for i, item in enumerate(project.lights):
            if item["id"] == state.get("selectedAssetID"):
                self.app.frames.selection_set(str(i))
                self.app.frames.see(str(i))
                break
        report = (project.data.get("deepSkySettings") or {}).get("lastReport")
        if matches_inputs(report, self.app.inputs):
            self.app.report = report
            self.app.refresh(keep=True)
        edits = len(project.data.get("editGraph", {}).get("operations", []))
        panels = len(project.mosaic_panels)
        note = f"    ·    {panels} 块面板，见处理工具 → 面板拼接" if panels else ""
        self.app.status.set(f"工程已打开    ·    {edits} 步编辑    ·    {len(project.data.get('layers', []))} 个图层{note}")
        if project.legacy_warnings:
            messagebox.showwarning("旧工程中的外部文件",
                                   f"有 {len(project.legacy_warnings)} 项仅保留路径引用，另存时不会复制。\n" +
                                   "\n".join(project.legacy_warnings[:6]), parent=self.app.root)

    def open(self):
        path = filedialog.askdirectory(title="选择 .photonstack 工程或含 project.json 的文件夹",
                                       parent=self.app.root, mustexist=True)
        if path:
            self.read(Path(path))

    def restore(self, *_):
        i = self.versions.current()
        if i >= 0:
            revision = self.revisions[i][0]
            self.refresh()
            if revision != self.project.snapshot.revision:
                self.read(self.project.snapshot.root, revision)

    def read(self, root, revision=None):
        if not self.can_replace():
            return

        def load():
            project = Project.open(root, revision)
            versions = journal.history(project.snapshot.root) if project.snapshot.latest else []
            return project, project.settings(self.app.worker.defaults), versions

        self.app.submit(load, lambda data: self.start(*data), False)

    def save(self, copy=False):
        snap = self.project.snapshot
        if copy or not snap or not snap.latest:
            name = filedialog.asksaveasfilename(title="创建新工程", defaultextension=".photonstack",
                                                 parent=self.app.root)
            if not name:
                return
            target = Path(name)
            if target.exists():
                raise FileExistsError("另存工程需要一个全新的名称")
        else:
            target = snap.root
        values = self.app.values_now()
        selection = self.app.frames.selection()
        index = int(selection[0]) if selection else None
        report = self.app.report

        def write():
            self.app.worker.validate(values, self.app.inputs)
            self.project.save(target, values, report, index)
            return journal.history(target)

        def done(versions):
            self.saved = values
            self.refresh(versions)
            self.app.status.set(f"已保存版本 #{self.project.snapshot.revision}    ·    {target}")

        self.app.submit(write, done, False)

    def relink(self):
        selected = self.app.frames.selection()
        if not selected:
            return
        index = int(selected[0])
        old = self.app.inputs[index]
        path = filedialog.askopenfilename(title=f"重新链接   {reference(old).name}", parent=self.app.root)
        if not path:
            return
        hashes = relink.evidence(self.project.data, self.app.report)
        if relink.key(self.project.lights[index]["originalURL"]) not in hashes and not messagebox.askyesno(
                "确认原片", f"没有原文件摘要。请确认这两条路径指向同一张原片。\n{old}\n{path}", parent=self.app.root):
            return
        self.app.submit(lambda: self.project.relink(index, path, self.app.report), self.relinked, False)

    def relink_folder(self):
        folder = filedialog.askdirectory(title="按 SHA-256 匹配亮场、面板、图层和蒙版，只重连内容完全一致的文件",
                                         parent=self.app.root, mustexist=True)
        if folder:
            self.app.submit(lambda: self.project.relink_folder(folder, self.app.report), self.relinked, False)

    def relinked(self, count):
        self.app.inputs = self.project.inputs
        self.app.report, self.app.cache = {}, None
        self.app.preview = self.app.preview_source = None
        self.app.draw()
        self.app.refresh(keep=True)
        self.app.status.set(f"已重连 {count or 1} 张原片，请重新分析。")

    def view(self, *_):
        index = self.outputs.current()
        if index >= 0:
            self.app.show_preview(str(self.project.products[self.names[index]].checked()))

    def source(self):
        selected = self.app.frames.selection()
        source = self.app.preview_source
        if not source and selected:
            source = self.app.inputs[int(selected[0])]
        return native(source) if source else None

    def layers(self):
        from layers import open_layers
        self.open_tool(open_layers, self.source())

    def composite(self):
        from composite_window import CompositeWindow
        self.open_tool(CompositeWindow, self.project)

    def edit(self):
        from editor import Editor
        self.open_tool(Editor, self.source(), self.project)

    def replay(self):
        from replay_window import ReplayWindow
        self.open_tool(ReplayWindow, self.project)

    def mosaic(self):
        from mosaic_window import MosaicWindow
        self.open_tool(MosaicWindow, self.project, self.app.report, self.relinked)

    def register(self):
        from registration import open_registration
        if len(self.app.inputs) < 2:
            raise ValueError("请先添加至少两张亮场。")
        index = int(self.app.values["registration.reference"].get())
        if index == -1 and matches_inputs(self.app.report, self.app.inputs):
            index = self.app.report.get("referenceIndex", -1)
        self.open_tool(open_registration, list(self.app.inputs), index)

    def open_tool(self, factory, *args):
        if self.tool and self.tool.winfo_exists():
            self.tool.lift()
            return

        def result(path, label, companions=(), parameters=None):
            self.project.add_result([path, *companions], label, parameters=parameters)
            self.refresh()
            self.app.status.set(f"{label}    ·    {path}")

        self.tool = factory(self.app.root, self.app.worker, *args, result)
        self.tool.transient(self.app.root)
        self.tool.grab_set()


def validate_locations(values, inputs):
    for path in inputs:
        native(path)
    for key in CALIBRATION:
        for item in paths_in_list(values[key]):
            native(item)
