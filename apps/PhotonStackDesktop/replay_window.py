"""Branch selection and non-destructive replay of recorded image edits."""
from dataclasses import replace
from pathlib import Path
from queue import SimpleQueue
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import edit_jobs as jobs
import edit_replay as replay
from editor import parameter_form
from tool_window import ToolWindow, row


class ReplayWindow(ToolWindow):
    def __init__(self, parent, worker, project, on_result):
        super().__init__(parent, worker, on_result)
        self.title("PhotonStack    /    编辑历史与重放")
        self.minsize(900, 610)
        self.project = project
        self.recipe = None
        self.steps = []
        self.index = -1
        self.values = {}
        self.stop = threading.Event()
        self.status = tk.StringVar(self)
        self.source = tk.StringVar(self)
        head = ttk.Frame(self, padding=(12, 8, 12, 0))
        head.pack(fill="x")
        line = row(head)
        ttk.Label(line, text="编辑分支    ").pack(side="left")
        ttk.Button(line, text="还原记录", command=self.load).pack(side="right")
        self.targets = ttk.Combobox(line, state="readonly")
        self.targets.pack(fill="x", expand=True, padx=(0, 8))
        self.targets.bind("<<ComboboxSelected>>", self.load)
        line = row(head)
        ttk.Label(line, text="起始图像    ").pack(side="left")
        ttk.Button(line, text="套用到另一张…", command=self.apply_to).pack(side="right")
        ttk.Entry(line, textvariable=self.source, state="readonly").pack(fill="x", expand=True, padx=(0, 8))

        footer = ttk.Frame(self, padding=12)
        footer.pack(side="bottom", fill="x")
        self.cancel = ttk.Button(footer, text="停止", command=self.stop.set, state="disabled")
        self.cancel.pack(side="right")
        self.progress = ttk.Progressbar(footer, maximum=1, length=130)
        self.progress.pack(side="right", padx=6)
        ttk.Label(footer, textvariable=self.status, wraplength=660).pack(side="left")
        controls = ttk.Frame(self, padding=12)
        controls.pack(side="right", fill="y")
        self.apply = ttk.Button(controls, text="重放并另存…", command=self.save)
        self.apply.pack(side="bottom", fill="x", pady=6)
        ttk.Label(controls, wraplength=330,
                  text="按原图分辨率重放已启用的步骤，单独保存新分支。不会合成工程图层，也不会修改原编辑图。"
                       "科学 FITS 副本可能丢失 WCS 和 BUNIT。").pack(side="bottom", fill="x", pady=6)
        self.form = ttk.Frame(controls, width=335)
        self.form.pack(fill="x")
        viewer = ttk.Frame(self, padding=(12, 10, 0, 0))
        viewer.pack(fill="both", expand=True)
        line = row(viewer)
        for label, action in (("启用 / 停用", self.toggle), ("上移", lambda: self.move(-1)),
                              ("下移", lambda: self.move(1)), ("查看起始图", self.preview_input)):
            ttk.Button(line, text=label, command=action).pack(side="left", padx=(0, 4))
        table = row(viewer)
        scroll = ttk.Scrollbar(table)
        scroll.pack(side="right", fill="y")
        self.table = ttk.Treeview(table, show="headings", columns=("order", "enabled", "name", "origin"),
                                  height=6, selectmode="browse", yscrollcommand=scroll.set)
        scroll.configure(command=self.table.yview)
        for key, title, width in (("order", "顺序", 55), ("enabled", "状态", 65), ("name", "操作", 170),
                                  ("origin", "来源", 100)):
            self.table.heading(key, text=title)
            self.table.column(key, width=width, stretch=key == "name")
        self.table.pack(fill="x", expand=True)
        self.table.bind("<<TreeviewSelect>>", self.select)
        self.preview_canvas(viewer)
        self.canvas.configure(height=235)
        self.refresh()

    def refresh(self):
        self.history = replay.History(self.project)
        self.targets["values"] = [name for name, _ in self.history.targets]
        if self.history.targets:
            self.targets.current(len(self.history.targets) - 1)
        self.load()

    def load(self, *_):
        if self.busy:
            return
        self.steps = []
        self.recipe = None
        self.source.set("")
        self.image = self.preview_source = None
        self.draw()
        self.progress["value"] = 0
        try:
            if self.targets.current() < 0:
                raise ValueError("工程还没有可重放的记录。先在单图编辑中应用一个步骤。")
            target = self.history.targets[self.targets.current()][1]
            self.recipe = self.history.plan(target)
            path = self.history.resolve(self.recipe)
            self.source.set(str(path) if path else "")
            self.steps = list(self.recipe.steps)
            if not self.steps:
                raise ValueError("这个节点没有可重放的单图步骤。")
            if not path:
                self.status.set("原片位于另一平台。请先重连原片，或明确选择另一张图套用。")
            else:
                self.status.set(self.recipe.anchor or "从起始图像按顺序处理。选择步骤可以查看和调整参数。")
        except (ValueError, KeyError, TypeError) as error:
            self.status.set(str(error))
        self.redraw(0)

    def apply_to(self):
        if not self.steps:
            return
        self.remember()
        path = filedialog.askopenfilename(parent=self, title="选择新原图，按当前步骤另存新分支")
        if path:
            self.recipe = replace(self.recipe, source=path, digest=None, anchor="")
            self.source.set(path)
            self.status.set("将使用新选择的图像。还原记录可切回已保存的分支。")
            self.redraw(self.index)
            self.preview_input()

    def preview_input(self):
        if self.source.get() and not self.busy:
            self.preview_path(Path(self.source.get()))

    def redraw(self, index):
        self.table.delete(*self.table.get_children())
        self.index = -1
        self.values = {}
        for i, step in enumerate(self.steps):
            self.table.insert("", "end", iid=str(i), values=(i+1, "启用" if step.enabled else "停用",
                              jobs.OPERATIONS[step.operation], "原生" if step.native else "工作台"))
        if self.steps:
            self.table.selection_set(str(index))
            self.table.see(str(index))
            self.select()
        else:
            for widget in self.form.winfo_children():
                widget.destroy()
        can_render = self.source.get() and any(s.enabled for s in self.steps)
        self.apply.state(["!disabled" if can_render else "disabled"])

    def remember(self):
        if self.index >= 0:
            values = {key: v.get() for key, v in self.values.items()}
            self.steps[self.index] = replace(self.steps[self.index], values=values)

    def select(self, *_):
        selection = self.table.selection()
        if self.busy or not selection or int(selection[0]) == self.index:
            return
        try:
            self.remember()
        except ValueError as error:
            self.status.set(str(error))
            self.table.selection_set(str(self.index))
            return
        self.index = int(selection[0])
        step = self.steps[self.index]
        self.values = parameter_form(self.form, step.operation, step.values)

    def toggle(self):
        if self.index >= 0:
            self.remember()
            step = self.steps[self.index]
            self.steps[self.index] = replace(step, enabled=not step.enabled)
            self.redraw(self.index)

    def move(self, delta):
        i = self.index
        j = i + delta
        if i >= 0 and 0 <= j < len(self.steps):
            self.remember()
            self.steps[i], self.steps[j] = self.steps[j], self.steps[i]
            self.redraw(j)

    def save(self):
        if self.busy or self.apply.instate(["disabled"]):
            return
        self.remember()
        source = Path(self.source.get())
        recipe = replace(self.recipe, steps=tuple(self.steps))
        suffix = replay.extension(self.worker, recipe.steps, source)
        if not recipe.digest and not messagebox.askyesno("确认起始图像",
                f"没有可核对的原始摘要。确认用以下文件另存新分支？\n{source}", parent=self, default="no"):
            return
        name = filedialog.asksaveasfilename(parent=self, title="保存重放结果，选择未使用的名称",
                                           initialfile=source.stem + "-replay" + suffix, defaultextension=suffix)
        if not name:
            return
        events = SimpleQueue()
        self.stop.clear()
        self.progress["value"] = 0

        def poll(finished):
            while not events.empty():
                i, total, label = events.get()
                self.progress["value"] = (i - 1) / total
                self.status.set(f"正在重放    {i} / {total}    {label}")
            if self.stop.is_set():
                self.status.set("将在当前步骤结束后停止。")
            if finished:
                self.cancel.state(["disabled"])

        def done(params):
            if params is None:
                self.status.set("已停止，未发布输出。")
                return
            self.on_result(Path(name), "编辑重放", parameters=params)
            self.refresh()
            self.progress["value"] = 1
            self.status.set(f"已保存新分支    {name}")
            self.preview_path(Path(name))

        def render():
            self.project.check_edit_target(name)
            return replay.render(self.worker, recipe, source, name,
                                 progress=lambda *args: events.put(args), cancelled=self.stop.is_set)

        self.submit(render, done, on_poll=poll)
        if self.busy:
            self.cancel.state(["!disabled"])
