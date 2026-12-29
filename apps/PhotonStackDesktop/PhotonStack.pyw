"""Portable desktop for the shared, versioned deep-sky workflow."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from queue import SimpleQueue
import tempfile
import tkinter as tk
from tkinter import filedialog, messagebox, ttk
from uuid import uuid4

from worker import Worker, bundled_worker, quoted


class Workspace:
    def __init__(self, root, worker):
        self.root, self.worker = root, worker
        self.jobs = ThreadPoolExecutor(max_workers=1)
        self.events = SimpleQueue()
        self.inputs, self.report, self.cache = [], {}, None
        self.busy = self.paused = False
        self.values = {k: tk.StringVar(value=v) for k, v in worker.defaults.items()}
        self.status = tk.StringVar(value="添加亮场或打开配方。原片只读，每次处理都会建立独立目录。")
        self.details = tk.StringVar()
        self.backend = tk.StringVar(value="auto")
        self.preview = self.preview_source = None
        root.title(f"PhotonStack    /    深空工作台     {worker.capabilities['engineVersion']}")
        root.geometry("1120x760")
        root.minsize(930, 620)
        root.protocol("WM_DELETE_WINDOW", self.close)
        root.report_callback_exception = self.error
        toolbar = ttk.Frame(root, padding=10)
        toolbar.pack(fill="x")
        self.buttons = []
        for text, command in (("选择亮场", self.choose), ("打开配方", self.open_recipe),
                              ("另存配方", self.save_recipe), ("预检", lambda: self.run("preflight")),
                              ("分析", lambda: self.run("analyze")), ("堆栈", lambda: self.run("stack")),
                              ("处理主片", lambda: self.run("finish"))):
            button = ttk.Button(toolbar, text=text, command=command)
            button.pack(side="left", padx=2)
            self.buttons.append(button)
        self.pause = ttk.Button(toolbar, text="暂停", state="disabled", command=self.toggle)
        self.pause.pack(side="left")
        self.backends = ttk.Combobox(toolbar, textvariable=self.backend, state="readonly", width=8,
                                     values=["auto", *worker.capabilities["compiledBackends"]])
        self.backends.pack(side="right")
        ttk.Label(toolbar, text="计算  ").pack(side="right")

        bottom = ttk.Frame(root, padding=10)
        bottom.pack(side="bottom", fill="x")
        self.progress = ttk.Progressbar(bottom, maximum=1, length=140)
        self.progress.pack(side="right")
        ttk.Label(bottom, textvariable=self.status, wraplength=750).pack(anchor="w")
        split = ttk.Panedwindow(root, orient="horizontal")
        split.pack(fill="both", expand=True, padx=12)
        left, right = ttk.Frame(split), ttk.Frame(split, padding=(14, 0, 0, 0))
        split.add(left, weight=3)
        split.add(right, weight=2)
        self.canvas = tk.Canvas(left, bg="#10151d", height=298, width=500, highlightthickness=0)
        self.canvas.pack(fill="both", expand=True)
        self.canvas.bind("<Configure>", lambda _: self.draw())
        self.draw()
        row = ttk.Frame(left, padding=(0, 8))
        row.pack(fill="x")
        self.count = ttk.Label(row, text="0 张亮场")
        self.count.pack(side="left")
        show = ttk.Button(row, text="查看小图", command=self.thumbnail)
        show.pack(side="right")
        self.buttons.append(show)
        table = ttk.Frame(left)
        table.pack(fill="x")
        self.frames = ttk.Treeview(table, columns=("input", "decision", "stars", "fwhm"),
                                   show="headings", selectmode="browse", height=8)
        for col, title, width in (("input", "亮场", 225), ("decision", "筛选", 64),
                                  ("stars", "星点", 64), ("fwhm", "FWHM", 70)):
            self.frames.heading(col, text=title)
            self.frames.column(col, width=width, minwidth=42, stretch=col == "input")
        bar = ttk.Scrollbar(table, command=self.frames.yview)
        bar.pack(side="right", fill="y")
        self.frames.configure(yscrollcommand=bar.set)
        self.frames.pack(fill="x", expand=True)
        self.frames.bind("<<TreeviewSelect>>", self.frame_details)
        self.frames.bind("<Double-1>", lambda _: self.thumbnail())
        ttk.Label(left, textvariable=self.details, wraplength=490).pack(anchor="w", pady=5)
        groups = list(dict.fromkeys(f["group"] for f in worker.schema["fields"]))
        names = dict(calibration="校准", decode="解码", registration="配准", selection="筛片",
                     stack="堆栈", background="背景", denoise="降噪", develop="显影", crop="裁切", output="输出")
        self.groups = ttk.Combobox(right, state="readonly", values=[names.get(g, g) for g in groups])
        self.groups.pack(fill="x", pady=(0, 8))
        self.groups.current(0)
        self.editor = tk.Canvas(right, width=375, highlightthickness=0)
        scrollbar = ttk.Scrollbar(right, command=self.editor.yview)
        scrollbar.pack(side="right", fill="y")
        self.editor.configure(yscrollcommand=scrollbar.set)
        self.editor.pack(fill="both", expand=True)
        self.form = ttk.Frame(self.editor)
        window = self.editor.create_window(0, 0, anchor="nw", window=self.form)
        self.editor.bind("<Configure>", lambda e: self.editor.itemconfigure(window, width=e.width))
        self.form.bind("<Configure>", lambda _: self.editor.configure(scrollregion=self.editor.bbox("all")))
        self.groups.bind("<<ComboboxSelected>>", lambda _: self.edit_group(groups[self.groups.current()]))
        self.edit_group(groups[0])

    def error(self, _, error, traceback):
        messagebox.showerror("PhotonStack", str(error)[:1500], parent=self.root)

    def edit_group(self, group):
        for child in self.form.winfo_children():
            child.destroy()
        self.lockable = [self.groups, self.backends]
        self.editor.yview_moveto(0)
        for field in self.worker.schema["fields"]:
            if field["group"] != group:
                continue
            key = field["key"]
            title = field["chineseLabel"] or field["label"]
            if field["type"] in ("number", "integer"):
                title += f'   ({field["minimum"]} – {field["maximum"]})'
            ttk.Label(self.form, text=title, wraplength=345).pack(anchor="w", pady=(8, 2))
            row = ttk.Frame(self.form)
            row.pack(fill="x", padx=(0, 5))
            if key in ("calibration.darks", "calibration.biases", "calibration.flats"):
                def choose_files(k=key):
                    paths = filedialog.askopenfilenames(parent=self.root)
                    if paths:
                        self.values[k].set(" ".join(map(quoted, paths)))
                for label, action in (("选择", choose_files), ("清空", lambda k=key: self.values[k].set(""))):
                    button = ttk.Button(row, text=label, command=action, width=5)
                    button.pack(side="right")
                    self.lockable.append(button)
                control = ttk.Entry(row, textvariable=self.values[key], state="readonly")
            elif field["choices"]:
                control = ttk.Combobox(row, textvariable=self.values[key], state="readonly", values=field["choices"])
            else:
                control = ttk.Entry(row, textvariable=self.values[key])
            control.pack(fill="x", expand=True)
            self.lockable.append(control)

    def values_now(self):
        return {key: value.get() for key, value in self.values.items()}

    def load(self, paths, settings):
        if set(settings) != self.values.keys():
            raise ValueError("配方字段与引擎不匹配")
        for key, value in settings.items():
            self.values[key].set(value)
        self.inputs, self.report, self.cache = list(paths), {}, None
        self.preview = self.preview_source = None
        self.draw()
        self.refresh()
        self.status.set("先预检磁盘空间，再分析亮场或直接堆栈。")

    def choose(self):
        paths = filedialog.askopenfilenames(title="选择本批次的全部亮场", parent=self.root)
        if paths:
            settings = self.values_now()
            for key in ("registration.reference", "selection.overrides", "stack.weights"):
                settings[key] = self.worker.defaults[key]
            self.load(paths, settings)

    def open_recipe(self):
        path = filedialog.askopenfilename(title="打开深空配方", parent=self.root)
        if path:
            data = self.worker.inspect(path)
            self.load(data["inputs"], data["values"])

    def save_recipe(self):
        path = filedialog.asksaveasfilename(title="另存为新配方", defaultextension=".txt", parent=self.root)
        if path:
            self.worker.export(path, self.values_now(), self.inputs)
            self.status.set(f"已保存配方   {path}")

    def refresh(self):
        self.frames.delete(*self.frames.get_children())
        self.count.configure(text=f"{len(self.inputs)} 张亮场")
        self.details.set("")
        records = {r["index"]: r for r in self.report.get("frames", [])}
        for i, path in enumerate(self.inputs):
            frame = records.get(i)
            status = ("入选" if frame["selected"] else "排除") if frame else "—"
            self.frames.insert("", "end", iid=str(i), values=(
                Path(path).name, status, frame["starCount"] if frame else "—", frame["fwhm"] if frame else "—"))
        if self.inputs:
            self.frames.selection_set("0")

    def frame_details(self, *_):
        selected = self.frames.selection()
        if not selected:
            return
        i = int(selected[0])
        if self.preview_source and self.preview_source != self.inputs[i]:
            self.preview = self.preview_source = None
            self.draw()
            if not self.busy:
                self.status.set("双击文件名查看预览。")
        frame = next((r for r in self.report.get("frames", []) if r["index"] == i), {})
        self.details.set("  ·  ".join([self.inputs[i], *frame.get("reasons", []), *frame.get("warnings", [])]))

    def draw(self):
        c = self.canvas
        c.delete("all")
        center = c.winfo_width() // 2, c.winfo_height() // 2
        if self.preview:
            c.create_image(*center, image=self.preview)
        else:
            c.create_text(*center, text="选择亮场后双击文件名查看预览", fill="#b0bdcd")

    def thumbnail(self):
        selected = self.frames.selection()
        if self.busy or not selected:
            return
        source = self.inputs[int(selected[0])]
        self.preview = self.preview_source = None
        self.draw()

        def render():
            with tempfile.TemporaryDirectory() as folder:
                path = Path(folder) / "preview.png"
                info = self.worker.query("inspect", source)
                width = max(1, min(500, int(360 * info["width"] / info["height"]), info["width"]))
                self.worker.query("preview", "--input", source, "--width", str(width), "--output", path)
                return path.read_bytes()

        def display(data):
            if self.frames.selection() != selected:
                self.status.set("已切换亮场，双击文件名查看预览。")
                return
            self.preview = tk.PhotoImage(data=data)
            self.preview_source = source
            self.draw()
            self.status.set(f"快速预览   {Path(source).name}    ·    仅供浏览，未应用堆栈参数")

        self.submit(render, display, False)

    def run(self, action):
        if not self.inputs and action != "finish":
            raise ValueError("请先选择亮场或打开配方。")
        master = None
        if action == "finish":
            master = filedialog.askopenfilename(title="选择线性 RGB 主片", parent=self.root)
            if not master:
                return
        folder = filedialog.askdirectory(title="选择输出位置，处理时自动新建子目录", parent=self.root)
        if not folder:
            return
        target = Path(folder) / f"PhotonStack-{action}-{uuid4().hex[:10]}"
        values, backend = self.values_now(), self.backend.get()

        def complete(report):
            if action == "preflight":
                self.status.set(f"预检   {report['lightCount']} 帧   ·   预计需要 {report['plannedDiskBytes'] / 2**30:.2f} GiB")
                if report["issues"]:
                    messagebox.showwarning("预检", "\n".join(map(str, report["issues"])), parent=self.root)
                return
            if action != "finish":
                self.report = report
                self.refresh()
                self.cache = report.get("analysisCache") or None
            label = "处理完成" if action == "finish" else f"入选 {report['selectedCount']} / {report['inputCount']} 帧"
            self.status.set(f"{label}    ·    {target}")

        self.submit(lambda: self.worker.run(action, values, self.inputs, target, backend, self.events.put,
                                            cache=self.cache, master=master), complete, action != "preflight")

    def submit(self, job, complete, controllable):
        self.busy = True
        for control in self.buttons + self.lockable:
            control.state(["disabled"])
        if controllable and self.worker.capabilities["workerControl"] == "stdin-v1":
            self.pause.configure(state="normal")
        self.status.set("正在处理…")
        self.progress["value"] = 0
        future = self.jobs.submit(job)

        def poll():
            while not self.events.empty():
                event = self.events.get()
                self.progress["value"] = event["progress"]
                self.status.set(f"{event['stage']}    {event['step']} / {event['total']}")
            if not future.done():
                self.root.after(50, poll)
                return
            self.busy = self.paused = False
            self.pause.configure(state="disabled", text="暂停")
            for control in self.buttons + self.lockable:
                control.state(["!disabled"])
            self.status.set("任务未完成")
            self.progress["value"] = 0
            complete(future.result())
            self.progress["value"] = 1

        self.root.after(50, poll)

    def toggle(self):
        if self.worker.control(not self.paused):
            self.paused = not self.paused
            self.pause.configure(text="继续" if self.paused else "暂停")

    def close(self):
        if self.busy:
            messagebox.showinfo("PhotonStack", "请等待当前任务完成。若已暂停，请先点击继续。", parent=self.root)
            return
        self.jobs.shutdown()
        self.root.destroy()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--worker", type=Path, default=bundled_worker())
    parser.add_argument("--smoke-test", action="store_true")
    args = parser.parse_args()
    root = tk.Tk()
    root.withdraw()
    try:
        app = Workspace(root, Worker(args.worker))
        if args.smoke_test:
            root.update_idletasks()
            app.close()
            return
    except Exception as error:
        if not args.smoke_test:
            messagebox.showerror("PhotonStack", str(error), parent=root)
        root.destroy()
        raise
    root.deiconify()
    root.mainloop()


if __name__ == "__main__":
    main()
