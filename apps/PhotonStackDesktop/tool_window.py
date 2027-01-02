"""Shared Tk task lifecycle for tools with one background job and a preview."""
from concurrent.futures import ThreadPoolExecutor
from threading import Lock
import tkinter as tk
from tkinter import messagebox, ttk


class LatestProgress:
    """One replaceable display update per task. Never use for results or per-frame records."""

    def __init__(self):
        self._lock = Lock()
        self._event = None

    def put(self, event):
        with self._lock:
            self._event = event

    def take(self):
        with self._lock:
            event, self._event = self._event, None
            return event


def watch_task(widget, future, finish, on_poll=None, *, preview=False):
    """Observe one job on Tk's thread. A failing display cannot unlock a running job."""
    progress_error = None
    delay = 4 if preview else 50

    def poll():
        nonlocal progress_error, delay
        # Sample completion before taking progress so the final event isn't missed.
        finished = future.done()
        if on_poll is not None and progress_error is None:
            try:
                on_poll(finished)
            except Exception as error:
                progress_error = error
        if finished:
            finish(progress_error)
        else:
            delay = min(50, delay * 2)
            widget.after(delay, poll)

    widget.after(delay, poll)


def row(parent):
    frame = ttk.Frame(parent)
    frame.pack(fill="x", pady=4)
    return frame


def chooser(parent, label, value, choose):
    line = row(parent)
    ttk.Label(line, text=label, width=9).pack(side="left")
    ttk.Button(line, text="选择", width=6, command=choose).pack(side="right")
    path_field(line, value)


def path_field(parent, value):
    entry = ttk.Entry(parent, textvariable=value, state="readonly")
    entry.pack(fill="x", expand=True, padx=6)
    value.trace_add("write", lambda *_: entry.after_idle(entry.xview_moveto, 1))


class ToolWindow(tk.Toplevel):
    def __init__(self, parent, worker, on_result):
        super().__init__(parent)
        self.worker, self.on_result = worker, on_result
        self.executor = ThreadPoolExecutor(max_workers=1)
        self.busy = False
        self.image = self.preview_source = None
        self.protocol("WM_DELETE_WINDOW", self.close)

    def preview_canvas(self, parent):
        self.canvas = tk.Canvas(parent, width=465, height=350, bg="#10151d", highlightthickness=0)
        self.canvas.pack(fill="both", expand=True)
        self.canvas.bind("<Configure>", lambda _: self.draw())

    def preview_path(self, path, *, on_version=None):
        self.image = self.preview_source = None
        self.draw()
        width, height = self.canvas.winfo_width(), self.canvas.winfo_height()
        if not self.canvas.winfo_ismapped():
            width, height = 465, 350

        def display(data):
            if on_version:
                data, version = data
                on_version(version)
            self.image, self.preview_source = tk.PhotoImage(master=self, data=data), path
            self.draw()

        self.submit(lambda: self.worker.thumbnail(path, width, height, with_version=on_version is not None),
                    display, preview=True)

    def draw(self):
        self.canvas.delete("all")
        center = self.canvas.winfo_width() // 2, self.canvas.winfo_height() // 2
        if self.image:
            self.canvas.create_image(*center, image=self.image)
        else:
            self.canvas.create_text(*center, text="处理完成后在此切换预览", fill="#b0bdcd")

    def submit(self, job, done, preview=False, *, on_poll=None):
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
        animated = on_poll is None and str(self.progress.cget("mode")) == "indeterminate"
        if animated:
            self.progress.start()
        if not preview:
            self.status.set("正在处理，请稍候…")

        def unlock():
            self.busy = False
            if animated:
                self.progress.stop()
            for control in controls:
                control.state(["!disabled"])

        def fail(error):
            label = "预览失败" if preview else "处理失败"
            self.status.set(f"{label}    {str(error)[:180]}")
            messagebox.showerror(label, str(error)[:1400], parent=self)

        try:
            future = self.executor.submit(job)
        except Exception as error:
            unlock()
            fail(error)
            return

        def finish(progress_error):
            unlock()
            try:
                done(future.result())
                if progress_error is not None:
                    fail(progress_error)
            except Exception as error:
                fail(error)

        watch_task(self, future, finish, on_poll, preview=preview)

    def close(self):
        if self.busy:
            messagebox.showinfo("任务进行中", "请等当前任务完成后再关闭窗口。", parent=self)
        else:
            self.destroy()

    def destroy(self):
        self.executor.shutdown(wait=not self.busy, cancel_futures=True)
        super().destroy()
