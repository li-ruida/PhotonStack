"""Non-destructive, file-backed single-image editing. All pixels come from the worker."""
from pathlib import Path
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import edit_jobs as jobs
from tool_window import ToolWindow, chooser, row


def parameter_form(parent, operation, defaults):
    """Share the same controls and field definitions for edits and replay."""
    for child in parent.winfo_children():
        child.destroy()
    fields = jobs.fields(operation)
    columns = [parent]
    if len(fields) > 8:
        tabs = ttk.Notebook(parent)
        tabs.pack(fill="x")
        columns = []
        for title in ("基本", "高级"):
            page = ttk.Frame(tabs)
            tabs.add(page, text=title)
            columns.append(page)
    values = {}
    for i, field in enumerate(fields):
        line = row(columns[i // 8])
        value = values[field.key] = tk.StringVar(parent, defaults.get(field.key, field.default))
        ttk.Label(line, text=field.label, width=16).pack(side="left")
        if field.choices:
            entry = ttk.Combobox(line, textvariable=value, state="readonly", values=field.choices, width=18)
        else:
            entry = ttk.Entry(line, textvariable=value, width=20)
        entry.pack(fill="x", expand=True)
    return values


class Editor(ToolWindow):
    def __init__(self, parent, worker, source, project, on_result):
        super().__init__(parent, worker, on_result)
        self.project = project
        self.title("PhotonStack    /    单图编辑与导出")
        self.minsize(870, 540)
        self.source = tk.StringVar(self)
        self.status = tk.StringVar(self, "选择原图或处理产物。每一步都会另存新文件。")
        self.history, self.index = [], -1
        self.folder = None
        footer = ttk.Frame(self, padding=12)
        footer.pack(side="bottom", fill="x")
        self.progress = ttk.Progressbar(footer, mode="indeterminate", length=100)
        self.progress.pack(side="right")
        ttk.Label(footer, textvariable=self.status, wraplength=700).pack(anchor="w")
        header = ttk.Frame(self, padding=(12, 8, 12, 0))
        header.pack(fill="x")
        chooser(header, "当前图像", self.source, self.choose)
        controls = ttk.Frame(self, padding=12)
        controls.pack(side="right", fill="y")
        line = row(controls)
        ttk.Button(line, text="重置参数", command=self.configure_fields).pack(side="right")
        self.tools = ttk.Combobox(line, state="readonly", width=21, values=list(jobs.OPERATIONS.values()))
        self.tools.pack(fill="x", expand=True, padx=(0, 8))
        self.tools.bind("<<ComboboxSelected>>", self.configure_fields)
        self.tools.current(0)
        self.form = ttk.Frame(controls)
        self.form.pack(fill="x", pady=6)
        self.hint = tk.StringVar(self)
        ttk.Label(controls, textvariable=self.hint, wraplength=315).pack(anchor="w", pady=8)
        self.apply = ttk.Button(controls, command=self.save)
        self.apply.state(["disabled"])
        self.apply.pack(fill="x", pady=6)
        viewer = ttk.Frame(self, padding=(12, 12, 0, 12))
        viewer.pack(fill="both", expand=True)
        line = row(viewer)
        self.back = ttk.Button(line, text="撤销", width=6, command=lambda: self.move(self.index - 1))
        self.forward = ttk.Button(line, text="重做", width=6, command=lambda: self.move(self.index + 1))
        for button in (self.back, self.forward):
            button.pack(side="left", padx=(0, 4))
            button.state(["disabled"])
        self.steps = ttk.Combobox(line, state="readonly")
        self.steps.pack(fill="x", expand=True)
        self.steps.bind("<<ComboboxSelected>>", lambda _: self.move(self.steps.current()))
        self.preview_canvas(viewer)
        ttk.Label(viewer, text="快速预览仅供浏览。撤销和重做切换文件，已保存的结果会保留。").pack(anchor="w", pady=6)
        self.configure_fields()
        if source and Path(source).is_file():
            self.load(source)
        elif source:
            self.status.set("找不到所选图像，请重新选择或先重连原片。")

    def choose(self):
        source = filedialog.askopenfilename(parent=self, title="打开待处理图像")
        if source:
            self.load(Path(source))

    def load(self, source):
        self.history = [(Path(source), "原图", None)]
        self.folder = None
        self.move(0)

    def move(self, index):
        if self.busy or not 0 <= index < len(self.history):
            return
        path, name, identity = self.history[index]
        self.steps["values"] = [f"{i}    {label}    {p.name}" for i, (p, label, _) in enumerate(self.history)]
        self.apply.state(["disabled"])
        self.index = index
        self.steps.current(index)
        self.source.set(str(path))
        self.back.state(["!disabled" if index > 0 else "disabled"])
        self.forward.state(["!disabled" if index + 1 < len(self.history) else "disabled"])
        if self.operation == "remove-green":
            self.configure_fields()
        else:
            self.update_hint()
        self.status.set(f"当前使用    {path.name}")

        def verified(version):
            if identity is not None and identity != version:
                raise ValueError("文件已更改，请重新选择原图。")
            self.history[index] = (path, name, version)
            self.apply.state(["!disabled"])

        self.preview_path(path, on_version=verified)

    def configure_fields(self, *_):
        self.operation = list(jobs.OPERATIONS)[self.tools.current()]
        display = self.operation == "remove-green" and self.source.get() and Path(self.source.get()).suffix.lower() not in jobs.FITS
        defaults = {"green-method": "average-neutral", "preserve-lightness": "on", "green-threshold": "0"} if display else {}
        self.values = parameter_form(self.form, self.operation, defaults)
        self.update_hint()

    def update_hint(self):
        if self.operation == "fits-original":
            text = "完整复制当前 FITS 文件，并校验摘要。不转换数值或重写原始文件头。"
        elif self.operation == "export":
            text = ("用扩展名选择格式。科学 FITS 转整数图前检查截断风险。显示模式会改变数值。"
                    "自动位深为 TIFF 16 位、PNG 和有损格式 8 位。")
        elif jobs.extensions(self.operation, self.source.get(), self.worker)[0] == ".fits":
            text = "保存为浮点 FITS。副本可能丢失 WCS 坐标和 BUNIT 单位。如需保留完整文件头，请用 FITS 原样导出。"
        else:
            text = "保存为 16 位 TIFF 显示图。建议完成线性处理后再显影。"
        self.hint.set(text)
        self.apply.configure(text="导出副本…" if self.operation in ("export", "fits-original") else "应用并另存…")

    def save(self):
        if self.busy or self.index < 0 or self.apply.instate(["disabled"]):
            return
        path, _, identity = self.history[self.index]
        operation = self.operation
        suffixes = jobs.extensions(operation, path, self.worker)
        name = filedialog.asksaveasfilename(parent=self, title="请选择未使用的新文件名",
                                            initialdir=self.folder or path.parent,
                                            initialfile=f"{self.history[0][0].stem}-{operation}{suffixes[0]}",
                                            defaultextension=suffixes[0],
                                            filetypes=[("图像", " ".join("*" + s for s in suffixes))])
        if not name:
            return
        target = Path(name)
        values = {k: v.get() for k, v in self.values.items()}

        editing = operation not in ("export", "fits-original")

        def render(approval=None):
            self.project.check_edit_target(target)
            try:
                return jobs.submit(self.worker, path, target, operation, values, approval,
                                   expected_version=identity, record=editing)
            except jobs.ApprovalRequired as risk:
                return risk

        def publish(result):
            if isinstance(result, jobs.ApprovalRequired):
                if messagebox.askyesno("确认整数导出", f"{result}\n仍要继续导出吗？", parent=self, default="no"):
                    self.submit(lambda: render(result.source_sha), publish)
                else:
                    self.status.set("已取消导出。")
                return
            self.folder = target.parent
            parameters = {"singleImageOperation": operation, **result.values}
            if editing:
                parameters.update(editInput=str(path), editInputSHA256=result.input_digest,
                                  editOutputSHA256=result.output_digest)
            self.on_result(result.path, result.label, parameters=parameters)
            # An export must never make a lossy copy the next editing source.
            if editing:
                self.history[self.index + 1:] = [(target, result.label, None)]
                self.move(self.index + 1)
            self.status.set(f"{result.summary}    ·    {target}")

        self.submit(render, publish)
