"""Review ordered panels and run the worker's scientific FITS mosaic command."""
from dataclasses import dataclass, replace
from pathlib import Path
from queue import SimpleQueue
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import mosaic_jobs
import relink
from project_files import native, reference
from tool_window import ToolWindow


@dataclass(frozen=True)
class Panel:
    path: str
    digest: str | None
    # Retain the original project index when rearranging a local stitch.
    index: int | None = None


CHOICES = {
    "alignment": ("对齐", {"自动": "auto", "手动": "manual", "WCS": "wcs"}),
    "projection": ("投影", {"平面": "planar", "圆柱双精度": "cylindrical-precise", "原版圆柱": "cylindrical"}),
    "layout": ("布局", {"横排": "horizontal", "网格": "grid"}),
    "blend": ("融合", {"羽化": "feather", "平均": "average", "多频带": "multiband"}),
    "exposure-match": ("曝光匹配", {"开": "on", "关": "off"}),
    "background-match": ("背景匹配", {"自适应": "adaptive", "常量": "constant"}),
    "seam-diagnostics": ("接缝诊断", {"开": "on", "关": "off"}),
}
NUMBERS = {"overlap-pixels": ("重叠像素", "0"), "columns": ("网格列数", "2"),
           "alignment-width": ("对齐宽度", "2304"), "preview-width": ("预览宽度", "0")}
STAGES = {"read": "读取", "resize": "缩放", "project": "投影", "align": "对齐",
          "exposure": "匹配曝光", "blend": "融合", "normalize": "归一化", "write": "写入"}


class MosaicWindow(ToolWindow):
    def __init__(self, parent, worker, project, report, relinked, on_result):
        super().__init__(parent, worker, on_result)
        self.project, self.analysis, self.relinked = project, report, relinked
        self.panels, self.fields = [], {}
        self.title("PhotonStack    /    面板拼接")
        self.minsize(935, 560)
        self.status, self.detail = tk.StringVar(self), tk.StringVar(self)
        self.status.set("按拼接顺序添加面板。此处的增删、排序仅影响本次输出。")
        tools = ttk.Frame(self, padding=(12, 8))
        tools.pack(fill="x")
        for label, action in (("添加面板", self.choose), ("工程面板", self.restore), ("上次拼接", self.previous),
                              ("上移", lambda: self.move(-1)), ("下移", lambda: self.move(1)),
                              ("移除", self.remove), ("重连原片", self.reconnect), ("预览单张", self.single)):
            ttk.Button(tools, text=label, width=8, command=action).pack(side="left", padx=2)
        self.apply = ttk.Button(tools, text="拼接为 FITS…", command=self.run)
        self.apply.pack(side="right")

        options = ttk.Frame(self, padding=(12, 0, 12, 6))
        options.pack(fill="x")
        for i, (key, (label, values)) in enumerate({**CHOICES, **NUMBERS}.items()):
            col = 2 * (i % 6)
            ttk.Label(options, text=label).grid(row=i//6, column=col, sticky="w", pady=3)
            if key in CHOICES:
                item = ttk.Combobox(options, state="readonly", values=list(values), width=10 if key == "projection" else 7)
                item.current(0)
            else:
                item = ttk.Entry(options, width=8)
                item.insert(0, values)
            self.fields[key] = item
            item.grid(row=i//6, column=col+1, padx=(4, 10), sticky="ew")
            options.columnconfigure(col+1, weight=1)
        ttk.Label(options, text="预览宽度填 0 输出完整分辨率。自动对齐失败时，请核对重叠区域和星点，或手动设置重叠像素。").grid(
            row=2, column=0, columnspan=12, sticky="w", pady=(4, 0))
        line = ttk.Frame(self, padding=(12, 6, 12, 12))
        line.pack(side="bottom", fill="x")
        self.progress = ttk.Progressbar(line, maximum=1, length=150)
        self.progress.pack(side="right")
        ttk.Label(line, textvariable=self.status, wraplength=755).pack(anchor="w")
        body = ttk.Frame(self, padding=(12, 0, 12, 0))
        body.pack(fill="both", expand=True)
        preview = ttk.Frame(body, padding=(10, 0, 0, 0))
        preview.pack(side="right", fill="both")
        self.preview_canvas(preview)
        self.canvas.configure(width=355, height=210)
        ttk.Label(preview, textvariable=self.detail, wraplength=350).pack(anchor="w", pady=4)
        columns = (("index", "顺序", 42), ("file", "面板", 212), ("result", "对齐结果", 100),
                   ("matches", "匹配", 55), ("position", "位置", 108))
        self.table = ttk.Treeview(body, columns=[c[0] for c in columns], show="headings", selectmode="browse")
        for key, label, width in columns:
            self.table.heading(key, text=label)
            self.table.column(key, width=width, stretch=key == "file")
        scroll = ttk.Scrollbar(body, command=self.table.yview)
        scroll.pack(side="right", fill="y")
        self.table.configure(yscrollcommand=scroll.set)
        self.table.pack(fill="both", expand=True)
        self.table.bind("<Double-1>", lambda _: self.single())
        self.table.bind("<<TreeviewSelect>>", lambda _: self.describe())
        self.table.tag_configure("fallback", foreground="#bd4e10")
        if project.mosaic_panels:
            self.restore()
        else:
            self.refresh()

    def restore(self):
        try:
            paths = self.project.mosaic_inputs
            identities = self.project.mosaic_digests(self.analysis)
        except ValueError as exc:
            self.status.set(str(exc))
            self.refresh()
            return
        self.panels = [Panel(p, digest, i) for i, (p, digest) in enumerate(zip(paths, identities, strict=True))]
        self.status.set(f"工程面板共 {len(paths)} 张，顺序来自工程。请检查本次拼接参数。")
        self.refresh()

    def current(self):
        selected = self.table.selection()
        return int(selected[0]) if selected else None

    def previous(self):
        params = next((item["parameters"] for item in reversed(self.project.data.get("artifacts", []))
                       if "mosaicInputsV1" in item.get("parameters", {})), None)
        if not params:
            self.status.set("工程中没有可重用的拼接记录。")
            return
        # A previous run can have different inputs from the current native order.
        # Keep the recorded identities, even if a path has since been reused.
        panels = [Panel(p["path"], p["sha256"]) for p in relink.mosaic_rows(params)]
        choices = {k: next((label for label, v in mapping.items() if params.get(k) == v), None)
                   for k, (_, mapping) in CHOICES.items()}
        if not all(choices.values()) or not all(isinstance(params.get(k), str) for k in NUMBERS):
            raise ValueError("历史拼接参数不完整或版本不受支持。")
        for key, field in self.fields.items():
            if key in choices:
                field.set(choices[key])
            else:
                field.delete(0, "end")
                field.insert(0, params[key])
        self.panels = panels
        self.refresh()
        self.status.set("已载入上次拼接的面板、顺序与参数。运行前将重新核对原片摘要。")

    def describe(self):
        i = self.current()
        self.detail.set(self.panels[i].path if i is not None else "")

    def refresh(self, index=0, report=None):
        self.table.delete(*self.table.get_children())
        self.image = self.preview_source = None
        self.draw()
        if not report:
            self.progress["value"] = 0
        for i, panel in enumerate(self.panels):
            status, matches, xy = ("有摘要" if panel.digest else "未核验"), "", ""
            if report:
                p = report["placements"][i]
                status = "已回退" if p["fallback"] else p["model"]
                matches, xy = p["matches"], f'{p["x"]:.1f}, {p["y"]:.1f}'
            self.table.insert("", "end", iid=str(i), values=(i+1, reference(panel.path).name, status, matches, xy),
                              tags=("fallback",) if status == "已回退" else ())
        if self.panels:
            key = str(min(index, len(self.panels)-1))
            self.table.selection_set(key)
            self.table.see(key)
        self.describe()
        self.apply.state(["!disabled" if len(self.panels) >= 2 else "disabled"])

    def choose(self):
        paths = filedialog.askopenfilenames(parent=self, title="选择单张面板或已堆栈的主片")
        if not paths:
            return
        hashes = relink.evidence(self.project.data, self.analysis)
        index = len(self.panels)
        self.panels.extend(Panel(path, hashes.get(relink.key(path))) for path in paths)
        self.refresh(index)
        self.status.set(f"已选择 {len(self.panels)} 张，请核对拼接顺序。")

    def move(self, delta):
        i = self.current()
        if i is not None and 0 <= i + delta < len(self.panels):
            self.panels.insert(i+delta, self.panels.pop(i))
            self.refresh(i+delta)

    def remove(self):
        i = self.current()
        if i is not None:
            self.panels.pop(i)
            self.refresh(i)

    def single(self):
        i = self.current()
        if i is not None and not self.busy:
            self.preview_path(native(self.panels[i].path))

    def reconnect(self):
        i = self.current()
        if i is None:
            return
        panel = self.panels[i]
        if panel.index is None:
            raise ValueError("请选择工程面板。临时面板可直接移除后重新添加。")
        path = filedialog.askopenfilename(parent=self, title="重连工程面板原片")
        if not path or (not panel.digest and not messagebox.askyesno(
                "确认原片", f"没有已知摘要，请确认两条路径对应同一张面板。\n{panel.path}\n{path}", parent=self)):
            return

        def done(_):
            self.relinked(1)
            self.analysis = None
            paths, digests = self.project.mosaic_inputs, self.project.mosaic_digests()
            self.panels = [replace(p, path=paths[p.index], digest=digests[p.index]) if p.index is not None else p
                           for p in self.panels]
            self.refresh(i)
            self.status.set("已重连工程面板，请保存工程版本。")

        self.submit(lambda: self.project.relink_panel(panel.index, path, self.analysis), done)

    def run(self):
        options = {k: CHOICES[k][1][f.get()] if k in CHOICES else f.get().strip() for k, f in self.fields.items()}
        if not options["preview-width"].isascii() or not options["preview-width"].isdecimal():
            raise ValueError("预览宽度须为非负整数，0 表示完整分辨率。")
        small = int(options["preview-width"]) > 0
        unchecked = [p.path for p in self.panels if p.index is not None and not p.digest]
        if unchecked and not messagebox.askyesno(
                "确认工程面板", f"以下 {len(unchecked)} 张没有已知摘要，请确认原片后再继续。\n" +
                "\n".join(unchecked[:6]), parent=self):
            return
        label = "拼接预览" if small else "面板拼接"
        name = filedialog.asksaveasfilename(parent=self, title=f"{label} · 另存为新文件",
                                            defaultextension=".fits", filetypes=[("FITS", "*.fits")])
        if not name:
            return
        output = Path(name)
        self.project.check_edit_target(output)
        paths = [p.path for p in self.panels]
        expected = [p.digest for p in self.panels]
        events = SimpleQueue()
        self.refresh()

        def update(_):
            while not events.empty():
                event = events.get()
                self.progress["value"] = event["progress"]
                self.status.set(f'正在拼接    ·    {STAGES.get(event["stage"], event["stage"])}')

        def done(result):
            report, params = result
            self.on_result(output, label, parameters=params)
            self.panels = [replace(p, digest=source["sha256"])
                           for p, source in zip(self.panels, relink.mosaic_rows(params), strict=True)]
            self.progress["value"] = 1
            self.refresh(report=report)
            fallback = report["fallbackPanels"]
            pairs = len((report.get("seams") or {}).get("pairs", []))
            note = f'  ·  接缝 {pairs} 对' if report.get("seams") else ""
            reduced = sum(bool(p.get("reducedModel")) for p in report["placements"])
            if reduced:
                note += f"  ·  {reduced} 张简化变换"
            if report.get("wcsP95Pixels") is not None:
                note += f'  ·  WCS P95 {report["wcsP95Pixels"]:.3g} 像素'
            self.status.set(f'{label}    {report["width"]} × {report["height"]}  ·  '
                            f'{report["matches"]} 个匹配  ·  {fallback} 张回退{note}    {output.name}')
            if fallback:
                messagebox.showwarning("部分面板已回退", f"{fallback} 张未能自动对齐，请检查标记的面板和接缝。",
                                       parent=self)
            self.preview_path(output)

        self.submit(lambda: mosaic_jobs.run(self.worker, paths, output, options, events.put, expected=expected),
                    done, on_poll=update)
