"""Portable batch alignment tool. All registration and image decoding run in the worker."""
from pathlib import Path
from queue import SimpleQueue
import tkinter as tk
from tkinter import filedialog, messagebox, ttk
from uuid import uuid4

from tool_window import ToolWindow, chooser, row
from project_files import native, reference
import registration_jobs as jobs


def open_registration(parent, worker, inputs, reference_index, on_result):
    if len(inputs) < 2:
        raise ValueError("批量配准需要至少两张亮场。")
    if not -1 <= reference_index < len(inputs):
        raise ValueError("参考帧序号超出亮场范围。")
    return Registration(parent, worker, inputs, reference_index, on_result)


class Registration(ToolWindow):
    def __init__(self, parent, worker, inputs, reference_index, on_result):
        super().__init__(parent, worker, on_result)
        self.inputs = tuple(map(str, inputs))
        self.selected = set(range(len(inputs)))
        self.names = [reference(path).name for path in self.inputs]
        self.report, self.items = None, {}
        self.title("PhotonStack    /    批量配准")
        self.minsize(960, 585)
        self.output, self.saved, self.status = [tk.StringVar(self) for _ in range(3)]
        self.count, self.details = tk.StringVar(self), tk.StringVar(self)
        self.status.set("按亮场顺序显示。单击首列选择待配准帧，每次运行新建独立目录。")
        self.include = tk.BooleanVar(self, True)
        self.tolerance, self.minimum = tk.StringVar(self, "3"), tk.StringVar(self, "3")

        options = ttk.Frame(self, padding=(12, 10, 12, 0))
        options.pack(fill="x")
        line = row(options)
        ttk.Label(line, text="参考帧    ").pack(side="left")
        self.ref = ttk.Combobox(line, state="readonly", width=35,
                               values=[f"{i+1}   {name}" for i, name in enumerate(self.names)])
        self.ref.pack(side="left", fill="x", expand=True)
        self.ref.current(max(0, reference_index))
        self.ref.bind("<<ComboboxSelected>>", lambda _: self.changed_reference())
        ttk.Label(line, text="    对齐方式    ").pack(side="left")
        self.mode = ttk.Combobox(line, state="readonly", width=9, values=list(jobs.MODES.values()))
        self.mode.current(0)
        self.mode.pack(side="left")
        ttk.Label(line, text="    输出格式    ").pack(side="left")
        self.format = ttk.Combobox(line, state="readonly", width=7, values=[v.upper() for v in jobs.FORMATS])
        self.format.current(0)
        self.format.pack(side="left")
        line = row(options)
        ttk.Checkbutton(line, text="一并导出参考帧", variable=self.include).pack(side="left")
        for label, value, step, low in (("匹配容差（像素）", self.tolerance, .5, .1), ("最低匹配数", self.minimum, 1, 1)):
            ttk.Label(line, text=label).pack(side="left", padx=(20, 6))
            ttk.Spinbox(line, textvariable=value, from_=low, to=1000, increment=step, width=6).pack(side="left")
        ttk.Label(line, text="FITS 保留线性数值，TIFF 和 PNG 可能裁切亮度。").pack(side="right")
        chooser(options, "输出位置", self.output, self.choose_output)
        line = row(options)
        for label, action in (("全选", self.select_all), ("清空", self.clear), ("仅选当前", self.only),
                              ("设为参考", self.use_current)):
            ttk.Button(line, text=label, command=action, width=8).pack(side="left")
        ttk.Label(line, textvariable=self.count).pack(side="left", padx=15)
        ttk.Button(line, text="开始配准", command=self.run).pack(side="right")

        footer = ttk.Frame(self, padding=(12, 6, 12, 12))
        footer.pack(side="bottom", fill="x")
        self.progress = ttk.Progressbar(footer, length=170, maximum=1)
        self.progress.pack(side="right")
        ttk.Label(footer, textvariable=self.status, wraplength=750).pack(anchor="w")
        line = ttk.Frame(self, padding=(12, 6, 12, 0))
        line.pack(side="bottom", fill="x")
        ttk.Label(line, text="本次目录    ").pack(side="left")
        ttk.Entry(line, textvariable=self.saved, state="readonly").pack(fill="x")

        body = ttk.Frame(self, padding=(12, 4, 12, 0))
        body.pack(fill="both", expand=True)
        viewer = ttk.Frame(body, padding=(10, 0, 0, 0))
        viewer.pack(side="right", fill="both")
        self.preview_canvas(viewer)
        self.canvas.configure(width=340, height=205)
        line = row(viewer)
        ttk.Button(line, text="预览原图", command=lambda: self.preview(False)).pack(side="left")
        ttk.Button(line, text="预览配准结果", command=lambda: self.preview(True)).pack(side="right")
        ttk.Label(viewer, textvariable=self.details, wraplength=335, justify="left").pack(anchor="w")
        cols = (("choice", "参与", 55), ("index", "序号", 44), ("file", "亮场", 185),
                ("status", "结果", 103), ("matches", "匹配", 60), ("inliers", "内点比例", 76))
        self.table = ttk.Treeview(body, columns=[c[0] for c in cols], show="headings", selectmode="browse", height=13)
        for key, label, width in cols:
            self.table.heading(key, text=label)
            self.table.column(key, width=width, stretch=key == "file", anchor="w" if key == "file" else "center")
        scroll = ttk.Scrollbar(body, command=self.table.yview)
        scroll.pack(side="right", fill="y")
        self.table.configure(yscrollcommand=scroll.set)
        self.table.pack(fill="both", expand=True)
        for i, name in enumerate(self.names):
            self.table.insert("", "end", iid=str(i), values=("", i+1, name, "—", "—", "—"))
        self.table.bind("<Button-1>", self.click)
        self.table.bind("<space>", lambda _: self.toggle())
        self.table.bind("<<TreeviewSelect>>", lambda _: self.describe())
        self.changed_reference()

    def choose_output(self):
        path = filedialog.askdirectory(parent=self, title="选择配准结果的存放位置", mustexist=True)
        if path:
            self.output.set(path)

    def current(self):
        selection = self.table.selection()
        return int(selection[0]) if selection else self.ref.current()

    def changed_reference(self):
        index = str(self.ref.current())
        self.table.selection_set(index)
        self.table.see(index)
        self.refresh()

    def use_current(self):
        self.ref.current(self.current())
        self.changed_reference()

    def select_all(self):
        self.selected = set(range(len(self.inputs)))
        self.refresh()

    def clear(self):
        self.selected.clear()
        self.refresh()

    def only(self):
        if self.current() == self.ref.current():
            self.status.set("请选择一张参考帧之外的亮场。")
            return
        self.selected = {self.current()}
        self.refresh()

    def click(self, event):
        index = self.table.identify_row(event.y)
        if not self.busy and index and self.table.identify_column(event.x) == "#1":
            self.table.selection_set(index)
            self.toggle()
            return "break"

    def toggle(self):
        index = self.current()
        if not self.busy and index != self.ref.current():
            self.selected.symmetric_difference_update({index})
            self.refresh(index)
        return "break"

    def refresh(self, changed=None):
        ref = self.ref.current()
        self.count.set(f"待配准 {len(self.selected) - int(ref in self.selected)} / {len(self.inputs) - 1} 张")
        for i in range(len(self.inputs)) if changed is None else (changed,):
            self.table.set(str(i), "choice", "参考" if i == ref else ("✓" if i in self.selected else "—"))

    def describe(self):
        i = self.current()
        item = self.items.get(i)
        lines = [self.inputs[i]]
        if item:
            if not item["ok"]:
                lines.append(f"{item['errorCode']}   {item['message']}")
            else:
                lines.append(Path(item["output"]).name)
                if not item["reference"]:
                    lines.append(f"检测到星点 {item['detectedMovingStars']}    参考帧 {item['detectedReferenceStars']}")
        self.details.set("\n".join(lines))
        if self.preview_source not in (self.inputs[i], (item or {}).get("output")):
            self.image = self.preview_source = None
            self.draw()

    def preview(self, result):
        i = self.current()
        item = self.items.get(i)
        if result and not (item and item["ok"]):
            self.status.set("所选帧没有可用的配准输出。")
            return
        path = item["output"] if result else self.inputs[i]

        def display(data):
            if self.current() == i:
                self.image, self.preview_source = tk.PhotoImage(master=self, data=data), path
                self.draw()

        self.submit(lambda: self.worker.thumbnail(native(path), 340, 205), display, preview=True)

    def run(self):
        if self.busy:
            return
        ref = self.ref.current()
        moving = self.selected - {ref}
        if not moving:
            self.status.set("请勾选至少一张待配准的亮场。")
            return
        if not self.output.get():
            self.choose_output()
        if not self.output.get():
            return
        target = Path(self.output.get()) / f"PhotonStack-register-{uuid4().hex[:12]}"
        options = dict(mode=list(jobs.MODES)[self.mode.current()], format_name=self.format.get().lower(),
                       include_reference=self.include.get(), tolerance=self.tolerance.get(), minimum=self.minimum.get())
        self.report, self.items = None, {}
        self.image = self.preview_source = None
        self.draw()
        self.describe()
        self.progress["value"] = 0
        self.saved.set("")
        for i in range(len(self.inputs)):
            status = "等待" if i in moving else ("参考" if i == ref else "未选择")
            self.row_status(i, status)
        events = SimpleQueue()

        def update(finished):
            while not events.empty():
                i, step, total, stage = events.get()
                self.progress["value"] = step / total
                self.status.set(f"已处理 {step} / {total}    {self.names[i]}")
                self.table.set(str(i), "status", "失败" if stage.endswith("failed") else "已处理")
            if finished:
                for i in moving:
                    if self.table.set(str(i), "status") == "等待":
                        self.table.set(str(i), "status", "未完成")

        self.submit(lambda: jobs.run(self.worker, self.inputs, ref, moving, target,
                                     on_progress=events.put, **options), self.complete, on_poll=update)
        if self.busy:
            self.status.set("正在读取参考帧…")

    def row_status(self, i, status, matches="—", ratio="—"):
        for key, text in (("status", status), ("matches", matches), ("inliers", ratio)):
            self.table.set(str(i), key, text)

    def complete(self, report):
        self.report = report
        self.saved.set(report["outputDirectory"])
        self.items = {item["index"]: item for item in report["items"]}
        moving, copies = [], []
        for i, item in self.items.items():
            if not item["ok"]:
                self.row_status(i, "失败")
            elif item["reference"]:
                copies.append(Path(item["output"]))
                self.row_status(i, "参考已导出")
            else:
                moving.append(Path(item["output"]))
                status = "成功 · 回退" if item["usedFallback"] else "成功"
                self.row_status(i, status, item["matches"], f"{item['inlierRatio']:.1%}")
        failed = report["failedFrames"]
        self.status.set(f"配准成功 {len(moving)} 张    失败 {failed} 张    导出参考帧 {len(copies)} 张"
                        + ("    选择失败帧查看详情。" if failed else ""))
        self.progress["value"] = 1
        if not moving:
            self.describe()
            messagebox.showwarning("配准未成功", "没有亮场成功配准。请查看失败帧的具体原因或更换参考帧。", parent=self)
            return
        self.on_result(moving[0], f"批量配准 · {len(moving)} 张",
                       companions=(*moving[1:], *copies, Path(self.saved.get()) / "registration.json"))
        first = next(str(i) for i, item in self.items.items() if item["ok"] and not item["reference"])
        self.table.selection_set(first)
        self.table.see(first)
        self.describe()
        self.preview(True)
