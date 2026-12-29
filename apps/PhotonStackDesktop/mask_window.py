"""Paint normalized paths with a lightweight guide. Only worker renders can be applied."""
from dataclasses import replace
from pathlib import Path
import tempfile
import tkinter as tk
from tkinter import ttk

import composite_jobs as jobs
from mask_recipe import Plan, Stars, Stroke
from tool_window import ToolWindow, row

BASES = {"stars": "星点", "black": "全黑", "white": "全白", "file": "现有文件"}
VIEWS = ("蒙版", "图层原图", "应用蒙版后")


def pin(source, record):
    return replace(source, digest=record["sha256"], input_digest=record["inputSHA256"]) if record else None


class MaskWindow(ToolWindow):
    def __init__(self, parent, layer, on_result):
        super().__init__(parent, parent.worker, on_result)
        self.title("PhotonStack    /    星点与画笔蒙版")
        self.minsize(830, 545)
        self.layer = layer
        plan = layer.plan or (Plan("file") if layer.mask else Plan("stars", Stars()))
        self.strokes, self.redo, self.drag = list(plan.strokes), [], []
        self.rendered, self.views = None, {}
        self.status = tk.StringVar(self)
        self.base = tk.StringVar(self, BASES[plan.base])
        self.view = tk.StringVar(self, VIEWS[0])
        self.mode = tk.StringVar(self, "显露")
        self.diameter, self.opacity = tk.StringVar(self, ".05"), tk.StringVar(self, "1")
        footer = ttk.Frame(self, padding=10)
        footer.pack(side="bottom", fill="x")
        self.progress = ttk.Progressbar(footer, mode="indeterminate", length=110)
        self.progress.pack(side="right", padx=6)
        ttk.Label(footer, textvariable=self.status, wraplength=655).pack(anchor="w")

        panel = ttk.Frame(self, padding=12)
        panel.pack(side="left", fill="y")
        bases = ["stars", "black", "white"]
        if layer.mask and plan.base == "file":
            bases.insert(0, "file")
        self.choices = {BASES[k]: k for k in bases}

        def choice(title, var, choices):
            line = row(panel)
            ttk.Label(line, text=title).pack(side="left")
            ttk.Combobox(line, state="readonly", textvariable=var, values=list(choices), width=12).pack(side="right")

        def entry(title, var):
            line = row(panel)
            ttk.Label(line, text=title).pack(side="left")
            item = ttk.Entry(line, textvariable=var, width=11)
            item.pack(side="right")
            return item

        choice("蒙版底图", self.base, self.choices)
        stars = plan.stars or Stars()
        self.star_fields, self.star_controls = {}, []
        for key, title in (("radius", "星点半径 1–32"), ("largeRadius", "大星半径 1–64"),
                           ("sigmaThreshold", "检测阈值 0.1–20"), ("minPeak", "最低峰值 0–1"), ("maxStars", "星数上限")):
            var = tk.StringVar(self, str(getattr(stars, key)))
            self.star_fields[key] = var
            self.star_controls.append(entry(title, var))
        self.layered = tk.BooleanVar(self, stars.layered)
        layered = ttk.Checkbutton(panel, text="分层处理大星", variable=self.layered)
        layered.pack(anchor="w", pady=3)
        self.star_controls.append(layered)
        if layer.mask and plan.stars:
            ttk.Label(panel, text="原生半径按工程预览尺寸放大。").pack(anchor="w")
        ttk.Separator(panel).pack(fill="x", pady=7)
        choice("画笔", self.mode, ["显露", "遮挡"])
        entry("笔径 / 短边 0.0001–1", self.diameter)
        entry("不透明度 0–1", self.opacity)
        line = row(panel)
        ttk.Button(line, text="撤销", command=self.undo, width=8).pack(side="left")
        ttk.Button(line, text="重做", command=self.redo_stroke, width=8).pack(side="right")
        choice("查看", self.view, VIEWS)
        line = row(panel)
        ttk.Button(line, text="重新预览", command=self.preview).pack(side="left")
        self.apply_button = ttk.Button(line, text="应用蒙版", command=self.apply)
        self.apply_button.pack(side="right")
        viewer = ttk.Frame(self, padding=(0, 10, 12, 0))
        viewer.pack(fill="both", expand=True)
        self.preview_canvas(viewer)
        self.canvas.configure(width=540, height=365, cursor="crosshair")
        self.canvas.bind("<ButtonPress-1>", self.begin)
        self.canvas.bind("<B1-Motion>", self.extend)
        self.canvas.bind("<ButtonRelease-1>", self.end)
        ttk.Label(viewer, wraplength=500, text="在蒙版或原图上拖动画笔。青色指示显露，橙色指示遮挡。"
                  "指示线只标记轨迹，重新预览后可查看全幅渲染。画笔输出为 8 位灰阶，边缘可能与 Mac 原生画笔不同。"
                  ).pack(anchor="w", pady=8)
        for var in (self.base, self.layered, *self.star_fields.values()):
            var.trace_add("write", self.changed)
        self.view.trace_add("write", lambda *_: self.draw())
        self.changed()
        self.transient(parent)
        self.grab_set()
        parent.busy = True
        self.after_idle(self.preview)

    def destroy(self):
        super().destroy()
        self.master.busy = False
        if self.master.winfo_exists():
            self.master.grab_set()

    def changed(self, *_):
        self.rendered = None
        self.apply_button.state(["disabled"])
        for control in self.star_controls:
            control.state(["!disabled" if self.base.get() == BASES["stars"] else "disabled"])
        self.status.set(f"共 {len(self.strokes)} 笔。参数已修改，当前底图为上次预览。请重新预览后应用。")
        self.draw()

    def _selection(self):
        base = self.choices[self.base.get()]
        stars = None
        if base == "stars":
            try:
                stars = Stars(layered=self.layered.get(), **{
                    k: (float if k in ("sigmaThreshold", "minPeak") else int)(v.get())
                    for k, v in self.star_fields.items()})
            except ValueError as error:
                raise ValueError("请检查星点参数和取值范围。") from error
        previous = self.layer.plan
        plan = Plan(base, stars, tuple(self.strokes))
        if previous and replace(previous, pixels=None) == plan:
            plan = previous
        use_file = base == "file" or (base == "stars" and previous and previous.base == "stars")
        return replace(self.layer, mask=self.layer.mask if use_file else None, plan=plan)

    def preview(self):
        if self.busy or self.drag:
            return
        layer = self._selection()
        self.rendered = None
        self.apply_button.state(["disabled"])
        width, height = max(480, self.canvas.winfo_width()), max(340, self.canvas.winfo_height())

        def job():
            previews = []

            def capture(source, mask):
                for image in (mask, source):
                    previews.append(self.worker.thumbnail(image, width, height))

            with tempfile.TemporaryDirectory(prefix="photonstack-mask-") as folder:
                preview = Path(folder) / "layer.png"
                _, params = jobs.run(self.worker, [replace(layer, blend="normal", opacity=1)], preview, on_mask=capture)
                previews.append(self.worker.thumbnail(preview, width, height))
                return previews, jobs.composite_rows(params)[0]

        def done(result):
            previews, record = result
            self.views = {view: tk.PhotoImage(master=self, data=data) for view, data in zip(VIEWS, previews)}
            plan = Plan.recorded(record["plan"])
            self.rendered = replace(layer, plan=plan, source=pin(layer.source, record["source"]),
                                    mask=pin(layer.mask, record["mask"]))
            # Pin even if the user switches away from the original file base and then back.
            self.layer = replace(self.layer, source=self.rendered.source, mask=self.rendered.mask or self.layer.mask)
            self.draw()
            self.apply_button.state(["!disabled"])
            size = plan.pixels.split(":")[0].replace("x", " × ")
            self.status.set(f"已按 {size} 渲染蒙版，共 {len(self.strokes)} 笔。可以继续绘画或应用。")

        self.submit(job, done)

    def apply(self):
        if self.rendered and not self.busy and not self.drag:
            self.on_result(self.rendered)
            self.destroy()

    def undo(self):
        if self.strokes and not self.busy:
            self.redo.append(self.strokes.pop())
            self.changed()

    def redo_stroke(self):
        if self.redo and not self.busy:
            self.strokes.append(self.redo.pop())
            self.changed()

    def frame(self):
        w, h = self.image.width(), self.image.height()
        return self.canvas.winfo_width() // 2 - w // 2, self.canvas.winfo_height() // 2 - h // 2, w, h

    def point(self, event):
        x, y, w, h = self.frame()
        return (event.x - x + .5) / w, (event.y - y + .5) / h

    def begin(self, event):
        if self.busy or not self.image or self.drag:
            return
        point = self.point(event)
        if not all(0 <= n <= 1 for n in point):
            return
        try:
            self.brush = Stroke("reveal" if self.mode.get() == "显露" else "hide",
                                float(self.diameter.get()), float(self.opacity.get()), (point,))
        except ValueError as error:
            raise ValueError("请检查画笔直径和不透明度。") from error
        self.drag = [point]
        self.draw()

    def extend(self, event):
        if self.drag:
            point = tuple(max(0, min(1, n)) for n in self.point(event))
            if point != self.drag[-1]:
                self.drag.append(point)
                self.guide(self.brush.mode, self.drag[-2:])

    def end(self, event):
        if self.drag:
            self.extend(event)
            self.strokes.append(replace(self.brush, points=tuple(self.drag)))
            self.drag = []
            self.redo.clear()
            self.changed()

    def guide(self, mode, points):
        x, y, w, h = self.frame()
        coords = [(x + a * w, y + b * h) for a, b in points]
        color = "#46d5f1" if mode == "reveal" else "#ff9952"
        if len(points) == 1:
            u, v = coords[0]
            self.canvas.create_oval(u-2, v-2, u+2, v+2, fill=color, outline="")
        else:
            self.canvas.create_line(*coords, width=2, fill=color, capstyle="round")

    def draw(self):
        self.image = self.views.get(self.view.get())
        super().draw()
        if self.image and not self.rendered:
            for stroke in self.strokes:
                self.guide(stroke.mode, stroke.points)
        if self.image and self.drag:
            self.guide(self.brush.mode, self.drag)
