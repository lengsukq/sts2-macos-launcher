using System;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using Godot;

namespace STS2MacBridge.Overlay
{
    /// <summary>Bounded startup diagnostics, independent of the HUD. No per-frame allocations.</summary>
    internal sealed class FrameDiagnostics
    {
        private const double DurationSeconds = 300;
        private const double WindowSeconds = 5;
        private static FrameDiagnostics? _active;
        private readonly SceneTree _tree;
        private readonly long _started = Stopwatch.GetTimestamp();
        private readonly DateTimeOffset _wallStarted = DateTimeOffset.UtcNow;
        private long _peakTicks;
        private long _lastFrame;
        private long _lastReport;
        private int _frames, _slow, _severe, _pauses;
        private double _maxMs, _totalMs;
        private readonly int[] _gc = new int[3];
        private TimeSpan _gcPause = GC.GetTotalPauseDuration();
        private readonly Performance.Monitor[] _pipelineMonitors;
        private readonly double[] _pipelinePrevious;

        private FrameDiagnostics(SceneTree tree)
        {
            _tree = tree;
            _lastFrame = _lastReport = _started;
            // Resolve by name so different Godot versions can omit unsupported counters.
            var monitors = new System.Collections.Generic.List<Performance.Monitor>();
            foreach (var monitor in Enum.GetValues<Performance.Monitor>())
            {
                if (monitor.ToString().Contains("PipelineCompilations", StringComparison.OrdinalIgnoreCase))
                    monitors.Add(monitor);
            }
            _pipelineMonitors = monitors.ToArray();
            _pipelinePrevious = new double[_pipelineMonitors.Length];
            for (int i = 0; i < _gc.Length; i++) _gc[i] = GC.CollectionCount(i);
            for (int i = 0; i < _pipelineMonitors.Length; i++)
                _pipelinePrevious[i] = ReadMonitor(_pipelineMonitors[i]);
        }

        public static void Install(SceneTree tree)
        {
            if (_active is not null) return;
            var session = new FrameDiagnostics(tree);
            tree.ProcessFrame += session.OnFrame;
            _active = session;
            Console.WriteLine("[STS2MacBridge][Perf] Startup diagnostics active for 300s; samples include loading and focus changes.");
        }

        private void OnFrame()
        {
            long now = Stopwatch.GetTimestamp();
            double ms = (now - _lastFrame) * 1000.0 / Stopwatch.Frequency;
            _lastFrame = now;
            if (ms >= 10000) _pauses++;
            else if (ms > 0)
            {
                _frames++;
                _totalMs += ms;
                if (ms > _maxMs)
                {
                    _maxMs = ms;
                    _peakTicks = now;
                }
                if (ms > 25) _slow++;
                if (ms >= 100) _severe++;
            }

            double elapsed = (now - _started) / (double)Stopwatch.Frequency;
            bool finished = elapsed >= DurationSeconds;
            if (!finished && (now - _lastReport) / (double)Stopwatch.Frequency < WindowSeconds) return;
            try
            {
                Report(elapsed);
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("[STS2MacBridge][Perf] Diagnostics stopped: " + ex.Message);
                finished = true;
            }
            finally
            {
                _lastReport = now;
                _frames = _slow = _severe = _pauses = 0;
                _maxMs = _totalMs = 0;
                if (finished)
                {
                    _tree.ProcessFrame -= OnFrame;
                    _active = null;
                }
            }
        }

        private void Report(double elapsed)
        {
            var text = new StringBuilder(256);
            text.Append(CultureInfo.InvariantCulture,
                $"[STS2MacBridge][Perf] t={elapsed:F1}s frames={_frames} avgMs={(_frames == 0 ? 0 : _totalMs / _frames):F2} maxMs={_maxMs:F2} over25={_slow} over100={_severe} pauses={_pauses}");
            if (_frames > 0)
                text.Append(CultureInfo.InvariantCulture, $" peakUtc={_wallStarted.Add(Stopwatch.GetElapsedTime(_started, _peakTicks)):O}");
            for (int i = 0; i < _gc.Length; i++)
            {
                int current = GC.CollectionCount(i);
                text.Append(CultureInfo.InvariantCulture, $" gc{i}={current - _gc[i]}");
                _gc[i] = current;
            }
            var pause = GC.GetTotalPauseDuration();
            text.Append(CultureInfo.InvariantCulture, $" gcPauseMs={Math.Max(0, (pause - _gcPause).TotalMilliseconds):F2}");
            _gcPause = pause;
            for (int i = 0; i < _pipelineMonitors.Length; i++)
            {
                double current = ReadMonitor(_pipelineMonitors[i]);
                if (double.IsFinite(current) && double.IsFinite(_pipelinePrevious[i]))
                    text.Append(CultureInfo.InvariantCulture, $" {_pipelineMonitors[i]}={Math.Max(0, current - _pipelinePrevious[i]):F0}");
                _pipelinePrevious[i] = current;
            }
            Console.WriteLine(text.ToString());
        }

        private static double ReadMonitor(Performance.Monitor monitor)
        {
            try { return Performance.GetMonitor(monitor); }
            catch { return double.NaN; }
        }
    }
}
