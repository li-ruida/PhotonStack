"""Edit a local layer stack and save a new rendition, leaving native layers intact."""
from dataclasses import dataclass, replace
from pathlib import Path
from queue import SimpleQueue
import tempfile
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import composite_jobs as jobs
import layer_sources as sources
from mask_recipe import Plan
from mask_window import BASES, MaskWindow, pin
from tool_window import ToolWindow

MODES = {"正常": "normal", "滤色": "screen", "变亮": "lighten", "正片叠底": "multiply", "叠加": "overlay"}
TITLES = {v: k for k, v in MODES.items()}


@dataclass
class Row:
    name: str
    source: sources.Source | str
    mask: sources.Source | str | None = None
    visible: bool = True
    mode: str = "正常"
    opacity: str = "1"
    invert: bool = False
    density: str = "1"
    feather: str = "0"
    plan: Plan | None = None

    @property
    def masked(self):
        return self.mask is not None or self.plan is not None

    @property
    def problem(self):
        return next((item for item in (self.source, self.mask) if isinstance(item, str)), "")

    def layer(self):
        if self.problem:
            raise ValueError(f"{self.name}    {self.problem}")
        try:
            return jobs.Layer(self.source, MODES[self.mode], float(self.opacity), self.mask, self.invert,
                              float(self.density), float(self.feather), self.plan)
        except (ValueError, KeyError) as exc:
            raise ValueError(f"请检查「{self.name}」的混合模式、不透明度和蒙版参数。") from exc


def native_row(resolver, item):
    try:
        source = resolver.native_source(item)
    except ValueError as error:
        source = str(error)
    params = item.get("parameters", {})
    mask = plan = None
    if item.get("maskArtifactID"):
        try:
            mask, plan = resolver.native_mask(item)
        except ValueError as error:
            # A missing mask can't silently turn into a fully opaque layer.
            mask = str(error)
    mode = item.get("blendMode", "normal")
    visible = item.get("isVisible", True)
    if (type(visible) is not bool or mode not in TITLES or not isinstance(params, dict)
            or mask and params.get("maskInverted", "false") not in ("true", "false")):
        raise ValueError("工程图层参数不受支持。请手动选择全尺寸图像。")
    return Row(item.get("name") or "图层", source, mask, visible, TITLES[mode],
               str(item.get("opacity", 1)), bool(mask and params.get("maskInverted") == "true"),
               str(params.get("maskDensity", 1)) if mask else "1",
               str(params.get("maskFeatherFraction", 0)) if mask else "0", plan)


class CompositeWindow(ToolWindow):
    def __init__(self, parent, worker, project, on_result):
        super().__init__(parent, worker, on_result)
        self.project, self.rows, self.active = project, [], None
        self.title("PhotonStack    /    图层合成")
        self.minsize(925, 535)
        self.status, self.detail = tk.StringVar(self), tk.StringVar(self)
        tools = ttk.Frame(self, padding=(12, 10))
        tools.pack(fill="x")
        for label, action in (("添加图层", self.add), ("工程图层", self.restore), ("上次合成", self.previous),
                              ("上移", lambda: self.move(-1)), ("下移", lambda: self.move(1)),
                              ("移除", self.remove), ("替换原图", self.replace_source)):
            ttk.Button(tools, text=label, command=action, width=8).pack(side="left", padx=2)
        self.save = ttk.Button(tools, text="另存显示成片…", command=self.run)
        self.save.pack(side="right")
        ttk.Button(tools, text="预览合成", command=lambda: self.run(True)).pack(side="right", padx=4)
        footer = ttk.Frame(self, padding=12)
        footer.pack(side="bottom", fill="x")
        self.progress = ttk.Progressbar(footer, maximum=1, length=146)
        self.progress.pack(side="right")
        ttk.Label(footer, textvariable=self.status, wraplength=730).pack(anchor="w")
        panel = ttk.Frame(self, padding=(12, 0))
        panel.pack(side="left", fill="y")
        ttk.Label(panel, text="从下向上叠加，最底下的可见图层决定画幅。各层左下角对齐。").pack(anchor="w", pady=5)
        columns = (("visible", "可见", 49), ("name", "图层", 166), ("mode", "混合", 80),
                   ("opacity", "不透明度", 74), ("mask", "蒙版", 82))
        box = ttk.Frame(panel)
        box.pack(fill="both", expand=True)
        self.table = ttk.Treeview(box, columns=[c[0] for c in columns], show="headings", selectmode="browse", height=8)
        for key, text, width in columns:
            self.table.heading(key, text=text)
            self.table.column(key, width=width, stretch=key == "name")
        scroll = ttk.Scrollbar(box, command=self.table.yview)
        scroll.pack(side="right", fill="y")
        self.table.configure(yscrollcommand=scroll.set)
        self.table.pack(fill="both", expand=True)
        self.table.tag_configure("issue", foreground="#be5416")
        self.table.bind("<<TreeviewSelect>>", self.select)
        self.fields = {}
        self.mask_controls = []
        for keys in ([("visible", "可见"), ("mode", "混合"), ("opacity", "不透明度 0–1")],
                     [("invert", "反相"), ("density", "浓度 0–1"), ("feather", "羽化 0–0.1")]):
            line = ttk.Frame(panel)
            line.pack(fill="x", pady=5)
            for key, label in keys:
                if key in ("visible", "invert"):
                    var = tk.BooleanVar(self)
                    item = ttk.Checkbutton(line, text=label, variable=var)
                else:
                    var = tk.StringVar(self)
                    ttk.Label(line, text=label).pack(side="left", padx=(12, 5))
                    if key == "mode":
                        item = ttk.Combobox(line, textvariable=var, values=list(MODES), state="readonly", width=9)
                    else:
                        item = ttk.Entry(line, textvariable=var, width=9)
                if key in ("invert", "density", "feather"):
                    self.mask_controls.append(item)
                self.fields[key] = var
                var.trace_add("write", lambda *_, k=key: self.change(k))
                item.pack(side="left")
        actions = ttk.Frame(panel)
        actions.pack(fill="x", pady=4)
        ttk.Button(actions, text="选择蒙版…", command=lambda: self.replace_source(True)).pack(side="left")
        ttk.Button(actions, text="清除蒙版", command=self.clear_mask).pack(side="left", padx=5)
        ttk.Button(actions, text="星点与画笔…", command=self.edit_mask).pack(side="left")
        ttk.Label(panel, text="彩色蒙版使用绿色通道和透明度。").pack(anchor="w")
        ttk.Label(panel, textvariable=self.detail, wraplength=445, justify="left").pack(anchor="w", pady=5)
        preview = ttk.Frame(self, padding=(0, 0, 12, 0))
        preview.pack(fill="both", expand=True)
        self.preview_canvas(preview)
        ttk.Label(preview, wraplength=398, text="合成只生成显示图。FITS 图层先按显示范围归一化。"
                  "需要保留科学原值时，请用单图编辑中的 FITS 原样导出。").pack(anchor="w", pady=5)
        try:
            self.restore()
        except ValueError as error:
            self.status.set(str(error))

    def restore(self):
        resolver = sources.Resolver(self.project)
        self.rows = [native_row(resolver, item) for item in self.project.data.get("layers", [])
                     if item.get("kind") != "mask"]
        self.refresh()
        self.status.set("本次修改不改变工程原图层。共享渲染与原生缩放、羽化或末位舍入可能不同。"
                        if self.rows else "请添加图层，或载入上次保存的合成记录。")

    def previous(self):
        params = next((a["parameters"] for a in reversed(self.project.data.get("artifacts", []))
                       if "compositeInputsV1" in a.get("parameters", {})), None)
        if params is None:
            self.status.set("工程中没有可复用的合成记录。")
            return
        self.rows = [Row(l.source.label, l.source, l.mask, True, TITLES[l.blend], str(l.opacity),
                         l.invert, str(l.density), str(l.feather), l.plan) for l in jobs.previous(self.project, params)]
        self.refresh()
        self.status.set("已载入上次输出的可见图层、顺序和参数。合成时会重新核验来源。")

    def invalidate(self):
        self.progress["value"] = 0
        self.image = self.preview_source = None
        self.draw()

    def refresh(self, index=0):
        self.invalidate()
        self.active = None
        self.table.delete(*self.table.get_children())
        for i in reversed(range(len(self.rows))):
            self.table.insert("", "end", iid=str(i))
            self.update_row(i)
        if self.rows:
            key = str(min(index, len(self.rows)-1))
            self.table.selection_set(key)
            self.table.see(key)
        self.select()

    def update_row(self, index):
        row = self.rows[index]
        mask = "待确认" if row.problem else BASES[row.plan.base] if row.plan else "已设置" if row.mask else "无"
        self.table.item(str(index), values=("是" if row.visible else "否", row.name, row.mode, row.opacity, mask),
                        tags=("issue",) if row.problem else ())

    def select(self, *_):
        selected = self.table.selection()
        self.active = None
        row = self.rows[int(selected[0])] if selected else None
        for control in self.mask_controls:
            control.state(["!disabled" if row and row.masked else "disabled"])
        self.detail.set("")
        if row:
            for key, field in self.fields.items():
                field.set(getattr(row, key))
            if row.problem:
                self.detail.set(row.problem)
            else:
                detail = str(row.source.path)
                if row.plan:
                    detail += f"\n{BASES[row.plan.base]}蒙版    ·    {len(row.plan.strokes)} 笔"
                if row.mask:
                    label = "半径参考图" if row.plan and row.plan.stars else "蒙版"
                    detail += f"\n{label}    {row.mask.path}"
                self.detail.set(detail)
            self.active = int(selected[0])

    def change(self, key):
        if self.active is not None:
            setattr(self.rows[self.active], key, self.fields[key].get())
            self.update_row(self.active)
            self.invalidate()
            self.status.set("参数已修改，请重新预览。")

    def add(self):
        files = filedialog.askopenfilenames(parent=self, title="按底层到顶层的顺序选择全尺寸图像")
        if files:
            rows = [Row(Path(p).name, sources.file_source(p)) for p in files]
            self.rows.extend(rows)
            self.refresh(len(self.rows)-1)

    def move(self, delta):
        i = self.active
        if i is not None and 0 <= i-delta < len(self.rows):
            self.rows.insert(i-delta, self.rows.pop(i))
            self.refresh(i-delta)

    def remove(self):
        if self.active is not None:
            self.rows.pop(self.active)
            self.refresh(self.active)

    def replace_source(self, mask=False):
        if self.active is None:
            return
        path = filedialog.askopenfilename(parent=self, title="选择全尺寸蒙版" if mask else "选择全尺寸图像")
        if path:
            source = sources.file_source(path)
            row = self.rows[self.active]
            if mask:
                self.rows[self.active] = replace(row, mask=source, plan=None)
            else:
                plan = replace(row.plan, pixels=None) if row.plan else None
                self.rows[self.active] = replace(row, source=source, name=source.label, plan=plan)
            self.refresh(self.active)

    def clear_mask(self):
        if self.active is not None:
            self.rows[self.active] = replace(self.rows[self.active], mask=None, plan=None, density="1", feather="0", invert=False)
            self.refresh(self.active)

    def confirm_brush(self, layers):
        if not any(layer.plan and layer.plan.strokes and not layer.plan.pixels for layer in layers):
            return True
        return messagebox.askyesno(
            "按共享画笔重绘蒙版", "共享画笔和 Mac 原生画笔的边缘覆盖率可能明显不同，尤其是大图粗笔画。"
            "要保持原蒙版像素，请在 Mac 的图层蒙版菜单中导出蒙版，然后在这里选择该文件。"
            "\n\n是否按共享画笔重新绘制？原生记录将保留。", default="no", parent=self)

    def edit_mask(self):
        if self.busy or self.active is None:
            return
        index = self.active
        row = self.rows[index]

        def apply(layer):
            self.rows[index] = replace(row, source=layer.source, mask=layer.mask, plan=layer.plan)
            self.refresh(index)
            self.status.set("蒙版已应用到当前图层。保存合成时会重新核验像素。")

        layer = row.layer()
        if not self.confirm_brush([layer]):
            return
        self.mask_editor = MaskWindow(self, layer, apply)
        return self.mask_editor

    def run(self, preview=False):
        visible = [row for row in self.rows if row.visible]
        layers = [row.layer() for row in visible]
        if not layers:
            raise ValueError("请添加至少一个可见图层。")
        if not self.confirm_brush(layers):
            return
        notes = []
        if any(layer.feather > 0 for layer in layers):
            notes.append("共享引擎按高斯权重羽化，边缘与 Mac 原生渲染可能不同。")
        for row in self.rows:
            for item in (row.source, row.mask):
                if row.visible and isinstance(item, sources.Source) and not item.digest and item.logical_path in self.project.products:
                    notes.append(f"该工程产物没有可核验的摘要    {item.path}")
        if notes and not messagebox.askyesno("确认显示合成", "\n".join(notes[:5]) + "\n是否继续？", parent=self):
            return
        output = None
        if not preview:
            name = filedialog.asksaveasfilename(parent=self, title="另存显示成片", defaultextension=".png",
                                                filetypes=[("16 位 PNG", "*.png"), ("32 位显示 FITS", "*.fits")])
            if not name:
                return
            output = Path(name)
            self.project.check_edit_target(output)
        self.invalidate()
        events = SimpleQueue()
        width, height = max(1, self.canvas.winfo_width()), max(1, self.canvas.winfo_height())

        def job():
            if output:
                return *jobs.run(self.worker, layers, output, events.put), None
            with tempfile.TemporaryDirectory(prefix="photonstack-layers-") as folder:
                temp = Path(folder) / "preview.png"
                report, params = jobs.run(self.worker, layers, temp, events.put)
                return report, params, self.worker.thumbnail(temp, width, height)

        def poll(_):
            while not events.empty():
                event = events.get()
                self.progress["value"] = event["progress"]
                if event.get("step"):
                    self.status.set(f'正在合成第 {event["step"]} 层，共 {len(layers)} 层')

        def done(result):
            report, params, data = result
            # A successful preview pins the exact inputs until replaced explicitly.
            for row, record in zip(visible, jobs.composite_rows(params), strict=True):
                row.source, row.mask = pin(row.source, record["source"]), pin(row.mask, record["mask"])
                if row.plan:
                    row.plan = Plan.recorded(record["plan"])
            self.progress["value"] = 1
            label = "图层合成" if output else "合成预览"
            self.status.set(f'{label}    ·    {len(layers)} 层    ·    {report["width"]} × {report["height"]}'
                            + (f"    ·    {output}" if output else ""))
            if output:
                self.on_result(output, label, parameters=params)
                self.preview_path(output)
            else:
                self.image = tk.PhotoImage(master=self, data=data)
                self.draw()

        self.submit(job, done, on_poll=poll)
