// Only for a disposable Windows runner. Changes the marker in response to a key
// while a separate area animates and a generated tone plays on Remote Audio.
using System;
using System.Drawing;
using System.IO;
using System.Media;
using System.Windows.Forms;

public sealed class MediaCheck : Form {
    private readonly Timer animation = new Timer { Interval = 33 };
    private readonly SoundPlayer player = new SoundPlayer();
    private int step;
    private Brush marker = Brushes.Black;

    private MediaCheck() {
        Text = "Kafes media check";
        ClientSize = new Size(960, 660);
        StartPosition = FormStartPosition.CenterScreen;
        DoubleBuffered = true;
        KeyPreview = true;
        animation.Tick += delegate {
            step++;
            Invalidate(new Rectangle(0, 120, 960, 540));
        };
        Shown += delegate {
            Activate();
            try {
                player.Stream = Tone();
                player.Load();
                player.PlayLooping();
            } catch (Exception) {
                Text += " (no playback)";
            }
        };
        FormClosed += delegate { player.Dispose(); };
    }

    protected override void OnKeyDown(KeyEventArgs e) {
        base.OnKeyDown(e);
        if (e.KeyCode == Keys.D) animation.Start();
        if (e.KeyCode == Keys.A) marker = Brushes.Lime;
        if (e.KeyCode == Keys.S) marker = Brushes.Magenta;
        Invalidate(new Rectangle(0, 0, 120, 120));
        Update();
    }

    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.FillRectangle(marker, 0, 0, 120, 120);
        for (int i = 0; i < 30; i++) {
            int value = (step * 7 + i * 9) % 170 + 30;
            using (var brush = new SolidBrush(Color.FromArgb(value, value, value))) {
                e.Graphics.FillRectangle(brush, i * 32, 120, 32, 540);
            }
        }
    }

    private static Stream Tone() {
        const int rate = 48000;
        var stream = new MemoryStream();
        var w = new BinaryWriter(stream);
        w.Write("RIFF".ToCharArray());
        w.Write(36 + rate * 2);
        w.Write("WAVEfmt ".ToCharArray());
        w.Write(16);
        w.Write((short)1);
        w.Write((short)1);
        w.Write(rate);
        w.Write(rate * 2);
        w.Write((short)2);
        w.Write((short)16);
        w.Write("data".ToCharArray());
        w.Write(rate * 2);
        for (int i = 0; i < rate; i++) {
            w.Write((short)(400 * Math.Sin(i * Math.PI * 880 / rate)));
        }
        w.Flush();
        stream.Position = 0;
        return stream;
    }

    [STAThread]
    public static void Main() {
        Application.EnableVisualStyles();
        Application.Run(new MediaCheck());
    }
}
