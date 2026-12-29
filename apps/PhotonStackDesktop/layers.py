"""Non-modal editor for reversible star layers and registered mono masters."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import tkinter as tk
from tkinter import filedialog, messagebox, simpledialog, ttk
from uuid import uuid4

import layers_jobs as jobs


def open_layers(parent, worker, source, on_result):
    return Layers(parent, worker, source, on_result)


def row(parent):
    frame = ttk.Frame(parent)
    frame.pack(fill="x", pady=4)
    return frame


def chooser(parent, label, value, choose):
    line = row(parent)
    ttk.Label(line, text=label, width=9).pack(side="left")
    ttk.Button(line, text="选择", width=6, command=choose).pack(side="right")
    entry = ttk.Entry(line, textvariable=value, state="readonly")
    entry.pack(fill="x", expand=True, padx=6)
    value.trace_add("write", lambda *_: entry.after_idle(entry.xview_moveto, 1))


def choose_image(parent, title, mono=False):
    fits = " ".join("*" + ext for ext in jobs.FITS)
    kinds = [("FITS", fits)] if mono else [("FITS / TIFF", fits + " *.tif *.tiff")]
    return filedialog.askopenfilename(parent=parent, title=title, filetypes=[*kinds, ("所有文件", "*")])


class Layers(tk.Toplevel):
    def __init__(self, parent, worker, source, on_result):
        super().__init__(parent)
        self.worker, self.on_result = worker, on_result
        self.executor = ThreadPoolExecutor(max_workers=1)
        self.busy = False
        self.image = self.preview_source = None
        self.title("PhotonStack    /    星点分层与通道合成")
        self.protocol("WM_DELETE_WINDOW", self.close)
        self.minsize(900, 570)
        self.output = tk.StringVar(self)
        self.status = tk.StringVar(self, "选择原图和无星图进行分层，或打开已有图层。每次另存到新目录。")
        self.saved = tk.StringVar(self)
        footer = ttk.Frame(self, padding=12)
        footer.pack(side="bottom", fill="x")
        chooser(footer, "输出位置", self.output, self.choose_output)
        self.progress = ttk.Progressbar(footer, mode="indeterminate", length=100)
        self.progress.pack(side="right")
        ttk.Label(footer, textvariable=self.status, wraplength=750).pack(anchor="w")
        self.tabs = ttk.Notebook(self)
        self.tabs.pack(side="left", fill="both", padx=(12, 6), pady=(12, 0))
        self.separate, self.mix, self.channels = [ttk.Frame(self.tabs, padding=12) for _ in range(3)]
        for page, title in ((self.separate, "星点分离"), (self.mix, "图层重组"), (self.channels, "通道合成")):
            self.tabs.add(page, text=title)
        self.setup_split()
        self.setup_mix()
        self.setup_channels()
        preview = ttk.Frame(self, padding=(6, 12, 12, 0))
        preview.pack(fill="both", expand=True)
        line = row(preview)
        ttk.Label(line, text="结果预览    ").pack(side="left")
        self.views = ttk.Combobox(line, state="readonly", width=22)
        self.views.pack(fill="x")
        self.views.bind("<<ComboboxSelected>>", lambda _: self.show_preview())
        self.canvas = tk.Canvas(preview, width=465, height=350, bg="#10151d", highlightthickness=0)
        self.canvas.pack(fill="both", expand=True)
        self.canvas.bind("<Configure>", lambda _: self.draw())
        ttk.Entry(preview, textvariable=self.saved, state="readonly").pack(fill="x", pady=(8, 0))

        if source and Path(source).suffix.lower() in jobs.FITS + jobs.TIFF:
            source = Path(source)
            if source.name in ("stars.fits", "starless.fits") and (source.parent / "layers.txt").is_file():
                self.open_existing(source.parent)
            else:
                self.original.set(str(source))

    def setup_split(self):
        pane = self.separate
        self.original, self.starless, self.prepared = [tk.StringVar(self) for _ in range(3)]
        self.restore = tk.BooleanVar(self)
        ttk.Label(pane, text="使用同一像素网格、同一单位的线性 FITS，或两张已显影的 TIFF。",
                  wraplength=385).pack(anchor="w", pady=(4, 8))
        chooser(pane, "原图", self.original, self.choose_original)
        chooser(pane, "无星图", self.starless, self.choose_starless)
        ttk.Separator(pane).pack(fill="x", pady=12)
        ttk.Label(pane, text="还没有无星图？先准备文件，再用自己的去星工具处理。"
                  "请保留输入文件，另存工具的输出。", wraplength=385).pack(anchor="w")
        ttk.Button(pane, text="准备外部工具输入", command=self.prepare).pack(anchor="w", pady=8)
        chooser(pane, "准备目录", self.prepared, self.choose_prepared)
        ttk.Checkbutton(pane, text="从准备目录恢复归一化 FITS 的原始单位和掩码",
                        variable=self.restore).pack(anchor="w", pady=4)
        ttk.Label(pane, text="勾选时使用准备目录内的原图副本。星点残差可能包含星云细节，请复核两层。",
                  wraplength=385).pack(anchor="w", pady=5)
        ttk.Button(pane, text="分离并打开图层", command=self.split).pack(fill="x", pady=8)

    def choose_original(self):
        path = choose_image(self, "选择线性 FITS 或显影 TIFF 原图")
        if path:
            self.original.set(path)
            self.starless.set("")
            self.prepared.set("")
            self.restore.set(False)

    def choose_starless(self):
        path = choose_image(self, "选择对齐的无星图")
        if path:
            self.starless.set(path)

    def choose_prepared(self):
        path = filedialog.askdirectory(parent=self, title="选择含 preparation.txt 的准备目录")
        if path:
            self.prepared.set(path)
            self.original.set(str(Path(path) / "original.fits"))
            self.starless.set("")
            self.restore.set(True)

    def prepare(self):
        if not self.original.get():
            raise ValueError("请先选择原图。")
        self.execute("prepare", jobs.prepare, self.original.get())

    def split(self):
        restore = self.restore.get()
        source = self.prepared.get() if restore else self.original.get()
        if not source or not self.starless.get():
            raise ValueError("请先选择原图或准备目录，并选择无星图。")
        self.execute("layers", jobs.split, source, self.starless.get(), restore)

    def setup_mix(self):
        self.directory, self.domain = tk.StringVar(self), tk.StringVar(self)
        chooser(self.mix, "图层目录", self.directory, self.choose_layers)
        ttk.Label(self.mix, textvariable=self.domain).pack(anchor="w", pady=6)
        self.values = {}
        for key, (_, label, low, high, default) in jobs.ADJUSTMENTS.items():
            line = row(self.mix)
            value = self.values[key] = tk.StringVar(self, str(default))
            ttk.Label(line, text=f"{label}    ({low} 至 {high})").pack(side="left")
            spin = ttk.Spinbox(line, textvariable=value, from_=low, to=high, increment=.05, width=14)
            spin.pack(side="right")
            if key == "nebula-gamma":
                self.gamma = spin
        line = row(self.mix)
        ttk.Button(line, text="读取重组配方", command=self.read_mix).pack(side="left")
        ttk.Button(line, text="恢复中性", command=self.settings).pack(side="right")
        ttk.Label(self.mix, text="线性 FITS 的中性重组保留原始字节。Gamma 仅用于显影 TIFF 图层。",
                  wraplength=380).pack(anchor="w", pady=10)
        ttk.Button(self.mix, text="重组并另存", command=self.render).pack(fill="x", pady=6)

    def choose_layers(self):
        path = filedialog.askdirectory(parent=self, title="打开包含 layers.txt 的图层目录")
        if path:
            self.open_existing(Path(path))

    def open_existing(self, path):
        try:
            self.set_layers(path)
        except (OSError, ValueError) as error:
            self.status.set(str(error))
            return
        self.status.set("已打开图层，重组时将再次校验来源。")
        self.set_views([path / name for name in jobs.LAYER_PREVIEWS])

    def set_layers(self, path):
        linear = jobs.linear_layers(path)
        self.directory.set(str(path))
        self.domain.set("线性 FITS" if linear else "显影 TIFF")
        self.gamma.state(["disabled" if linear else "!disabled"])
        self.settings()
        self.tabs.select(self.mix)

    def settings(self, values=None):
        for key, (_, _, _, _, default) in jobs.ADJUSTMENTS.items():
            self.values[key].set((values or {}).get(key, str(default)))

    def read_mix(self):
        linear = jobs.linear_layers(self.directory.get())
        path = filedialog.askopenfilename(parent=self, title="读取 recipe.json 或 session.json",
                                          filetypes=[("图层配方", "*.json")])
        if path:
            self.settings(jobs.load_settings(path, linear))

    def render(self):
        directory = self.directory.get()
        values = jobs.adjustments({k: v.get() for k, v in self.values.items()}, jobs.linear_layers(directory))
        self.execute("render", jobs.render, directory, values)

    def setup_channels(self):
        line = row(self.channels)
        self.preset = ttk.Combobox(line, values=list(jobs.PRESETS), state="readonly", width=9)
        self.preset.pack(side="left")
        self.preset.bind("<<ComboboxSelected>>", lambda _: self.use_preset())
        ttk.Button(line, text="新建配方", command=self.new_channels).pack(side="right")
        ttk.Button(line, text="打开配方", command=self.open_channels).pack(side="right")
        line = row(self.channels)
        self.table = ttk.Treeview(line, columns=("symbol", "file"), show="headings", height=4, selectmode="browse")
        self.table.heading("symbol", text="变量")
        self.table.column("symbol", width=75)
        self.table.heading("file", text="线性单色 FITS 母片")
        self.table.column("file", width=275)
        scroll = ttk.Scrollbar(line, command=self.table.yview)
        scroll.pack(side="right", fill="y")
        self.table.configure(yscrollcommand=scroll.set)
        self.table.pack(fill="x")
        self.table.bind("<Double-1>", lambda _: self.choose_master())
        self.master_path = tk.StringVar(self)
        self.table.bind("<<TreeviewSelect>>", self.selected_master)
        ttk.Entry(self.channels, textvariable=self.master_path, state="readonly").pack(fill="x")
        line = row(self.channels)
        for title, command in (("选择母片", self.choose_master), ("新增变量", self.add_master), ("移除", self.remove_master)):
            ttk.Button(line, text=title, command=command).pack(side="left", padx=(0, 4))
        self.expressions = []
        for name in "RGB":
            line = row(self.channels)
            ttk.Label(line, text=name, width=3).pack(side="left")
            value = tk.StringVar(self)
            self.expressions.append(value)
            ttk.Entry(line, textvariable=value).pack(fill="x")
        ttk.Label(self.channels, text="可用 +  -  *  /  及 abs、sqrt、min、max、pow，变量区分大小写。").pack(anchor="w")
        self.aligned = tk.BooleanVar(self)
        ttk.Checkbutton(self.channels, text="我确认母片已校准并配准至相同像素网格", variable=self.aligned).pack(
            anchor="w", pady=8)
        ttk.Button(self.channels, text="合成并另存线性 RGB", command=self.compose).pack(fill="x")
        self.new_channels()

    def new_channels(self):
        self.previous = None
        self.sources = {}
        self.preset.state(["!disabled"])
        self.preset.current(0)
        self.use_preset()

    def use_preset(self):
        names, expressions = jobs.PRESETS[self.preset.get()]
        self.sources = {s: self.sources.get(s, "") for s in names}
        self.update_table(expressions)

    def update_table(self, expressions=None):
        self.aligned.set(False)
        self.master_path.set("")
        self.table.delete(*self.table.get_children())
        for name, path in self.sources.items():
            self.table.insert("", "end", iid=name, values=(name, Path(path).name if path else "双击选择母片"))
        if self.sources:
            self.table.selection_set(next((s for s, p in self.sources.items() if not p), next(iter(self.sources))))
        if expressions:
            for value, expression in zip(self.expressions, expressions):
                value.set(expression)

    def selected_master(self, _):
        selection = self.table.selection()
        if selection:
            self.master_path.set(self.sources[selection[0]])

    def editable(self):
        if self.busy:
            return False
        if self.previous:
            self.status.set("已打开配方锁定了原始母片，可修改表达式。如需更换来源，请新建配方。")
            return False
        return True

    def choose_master(self):
        selection = self.table.selection()
        if self.editable() and selection:
            name = selection[0]
            path = choose_image(self, f"选择 {name} 单色母片", mono=True)
            if path:
                self.sources[name] = path
                self.update_table()

    def add_master(self):
        if not self.editable():
            return
        if len(self.sources) >= 16:
            raise ValueError("最多支持 16 张单色母片。")
        name = simpledialog.askstring("通道变量", "变量名（字母、数字、下划线）", parent=self)
        if name:
            if (name in self.sources or name in ("abs", "sqrt", "min", "max", "pow")
                    or not re.fullmatch("[A-Za-z_][A-Za-z0-9_]{0,31}", name)):
                raise ValueError("变量名不合法或已使用。")
            self.sources[name] = ""
            self.update_table()
            self.table.selection_set(name)
            self.table.see(name)

    def remove_master(self):
        if self.editable() and self.table.selection():
            del self.sources[self.table.selection()[0]]
            self.update_table()

    def open_channels(self):
        path = filedialog.askopenfilename(parent=self, title="打开合色目录中的 recipe.txt", filetypes=[("配方", "*.txt")])
        if not path:
            return
        if Path(path).name != "recipe.txt":
            raise ValueError("请选择合色目录中的 recipe.txt。")

        def loaded(report):
            self.previous = report
            self.sources = {s["name"]: s["path"] for s in report["sources"]}
            self.preset.set("自定义")
            self.preset.state(["disabled"])
            self.update_table(report["expressions"])
            self.aligned.set(True)
            self.status.set("配方来源和输出已经校验，可编辑表达式后另存。")
            self.set_views([Path(report["directory"]) / name for name in report["outputs"]])

        self.submit(lambda: jobs.open_channels(self.worker, path), loaded)

    def compose(self):
        if not self.aligned.get():
            raise ValueError("请确认所有单色母片已经校准并配准。")
        self.execute("channels", jobs.compose, dict(self.sources), [v.get() for v in self.expressions],
                     self.aligned.get(), self.previous)

    def choose_output(self):
        path = filedialog.askdirectory(parent=self, title="选择输出位置，处理时自动新建子目录")
        if path:
            self.output.set(path)

    def execute(self, action, operation, *args):
        if not self.output.get():
            self.choose_output()
        if not self.output.get():
            return
        folder = Path(self.output.get()) / f"PhotonStack-{action}-{uuid4().hex[:10]}"

        def publish(result):
            self.saved.set(str(result.path))
            self.status.set(result.summary)
            if action == "prepare":
                self.restore.set(result.path.suffix == ".fits")
                self.prepared.set(str(folder) if self.restore.get() else "")
                self.starless.set("")
            else:
                if action == "layers":
                    self.set_layers(folder)
                self.on_result(result.path, result.label, companions=result.companions)
            self.set_views(result.previews)

        self.submit(lambda: operation(self.worker, folder, *args), publish)

    def set_views(self, paths):
        self.preview_files = paths
        self.saved.set(str(paths[0].parent))
        self.views["values"] = [p.name for p in paths]
        self.views.current(0)
        self.show_preview()

    def show_preview(self):
        path = self.preview_files[self.views.current()]
        self.image = self.preview_source = None
        self.draw()
        width, height = self.canvas.winfo_width(), self.canvas.winfo_height()
        if not self.canvas.winfo_ismapped():
            width, height = 465, 350

        def display(data):
            self.image, self.preview_source = tk.PhotoImage(master=self, data=data), path
            self.draw()

        self.submit(lambda: self.worker.thumbnail(path, width, height), display, preview=True)

    def draw(self):
        self.canvas.delete("all")
        center = self.canvas.winfo_width() // 2, self.canvas.winfo_height() // 2
        if self.image:
            self.canvas.create_image(*center, image=self.image)
        else:
            self.canvas.create_text(*center, text="处理完成后在此切换预览", fill="#b0bdcd")

    def submit(self, job, done, preview=False):
        if self.busy:
            return
        self.busy = True
        controls = []

        def lock(parent):
            for item in parent.winfo_children():
                if isinstance(item, (ttk.Button, ttk.Entry, ttk.Checkbutton, ttk.Treeview, ttk.Notebook)):
                    if not item.instate(["disabled"]):
                        controls.append(item)
                        item.state(["disabled"])
                lock(item)

        lock(self)
        self.progress.start()
        if not preview:
            self.status.set("正在处理，请稍候…")
        future = self.executor.submit(job)

        def poll():
            if not future.done():
                self.after(60, poll)
                return
            self.busy = False
            self.progress.stop()
            for control in controls:
                control.state(["!disabled"])
            try:
                done(future.result())
            except Exception as error:
                label = "预览失败" if preview else "处理失败"
                self.status.set(f"{label}    {str(error)[:180]}")
                messagebox.showerror(label, str(error)[:1400], parent=self)

        self.after(60, poll)

    def close(self):
        if self.busy:
            messagebox.showinfo("任务进行中", "请等当前任务完成后再关闭图层窗口。", parent=self)
        else:
            self.destroy()

    def destroy(self):
        self.executor.shutdown(wait=not self.busy, cancel_futures=True)
        super().destroy()
