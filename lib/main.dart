import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;
import 'package:archive/archive_io.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';


void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: '聊天截图转文档',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: const Color(0xFF7B3FA0), useMaterial3: true),
        home: const HomePage(),
      );
}

/// s: me / other / sys
class Msg {
  String s;
  String t;
  double y;
  String? img; // 聊天里图片的缩略图
  int iw, ih;
  List<int>? sig;
  Msg(this.s, this.t, {this.y = 0, this.img, this.iw = 0, this.ih = 0, this.sig});
}

class Line {
  final String t;
  final Rect r;
  final List<int> c;
  String s = '';
  Line(this.t, this.r, this.c);
}

int dist(List<int> a, List<int> b) =>
    (a[0] - b[0]).abs() + (a[1] - b[1]).abs() + (a[2] - b[2]).abs();

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<XFile> files = [];
  List<Msg> msgs = [];
  bool busy = false;
  String prog = '';
  String preset = 'Soul';
  double topCut = 0.17, botCut = 0.30; // Soul 默认
  List<int>? meC, otC; // 记住“我/对方”气泡颜色
  final otherCtl = TextEditingController(text: '对方');
  final meCtl = TextEditingController(text: '我');
  final rec = TextRecognizer(script: TextRecognitionScript.chinese);

  @override
  void dispose() {
    rec.close();
    super.dispose();
  }

  void setPreset(String p) {
    setState(() {
      preset = p;
      if (p == 'Soul') {
        topCut = 0.17;
        botCut = 0.30;
      } else {
        topCut = 0.10;
        botCut = 0.10;
      }
    });
  }

  Future<void> pick() async {
    final list = await ImagePicker().pickMultiImage();
    if (list.isEmpty) return;
    setState(() => files = [...files, ...list]);
  }


  // ===== 录屏视频导入：每 0.5 秒取一帧，去掉几乎没变化的画面 =====
  List<int> signature(img.Image im) {
    final s = <int>[];
    final y0 = im.height * topCut, h = im.height * (1 - topCut - botCut);
    for (int y = 0; y < 32; y++) {
      for (int x = 0; x < 16; x++) {
        final p = im.getPixel(((x + 0.5) * im.width / 16).toInt(), (y0 + h * (y + 0.5) / 32).toInt());
        s.add(((p.r + p.g + p.b) / 3).round());
      }
    }
    return s;
  }

  double sigDiff(List<int> a, List<int> b) {
    int t = 0;
    for (int i = 0; i < a.length; i++) {
      t += (a[i] - b[i]).abs();
    }
    return t / a.length;
  }

  Future<void> pickVideo() async {
    final v = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (v == null) return;
    setState(() {
      busy = true;
      prog = '正在读取视频…';
    });
    try {
      final ctl = VideoPlayerController.file(File(v.path));
      await ctl.initialize();
      final dur = ctl.value.duration.inMilliseconds;
      await ctl.dispose();
      final dir = await getTemporaryDirectory();
      final out = <XFile>[];
      List<int>? last;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      int n = 0;
      List<int>? prevSample;
      for (int t = 0; t <= dur; t += 300) {
        setState(() => prog = '正在从视频取画面 ${t * 100 ~/ max(dur, 1)}%（已取 ${out.length} 张）');
        String p;
        try {
          final xf = await VideoThumbnail.thumbnailFile(
            video: v.path,
            thumbnailPath: '${dir.path}/f_${stamp}_$n.jpg',
            imageFormat: ImageFormat.JPEG,
            timeMs: t,
            quality: 92,
          );
          p = xf.path;
        } catch (_) {
          n++;
          continue;
        }
        n++;
        final im = img.decodeImage(await File(p).readAsBytes());
        if (im == null) continue;
        final sig = signature(im);
        final moving = prevSample != null && sigDiff(sig, prevSample) > 2.5; // 正在滑动，画面会糊
        prevSample = sig;
        if (moving) continue;
        if (last != null && sigDiff(sig, last) < 6) continue; // 和上一张几乎一样，跳过
        last = sig;
        out.add(XFile(p));
      }
      setState(() {
        files = [...files, ...out];
        prog = '从视频取到 ${out.length} 个画面，点“开始识别”。';
      });
    } catch (e) {
      setState(() => prog = '视频处理出错：$e');
    }
    setState(() => busy = false);
  }

  List<int> px(img.Image im, double x, double y) {
    final xi = x.clamp(0, im.width - 1).toInt();
    final yi = y.clamp(0, im.height - 1).toInt();
    final p = im.getPixel(xi, yi);
    return [p.r.toInt(), p.g.toInt(), p.b.toInt()];
  }

  static final _timeRe = RegExp(
      r'^(\d{1,2}[:：]\d{2}|昨天|前天|今天|星期.|周.|上午|下午|晚上|凌晨|\d{1,2}月\d{1,2}日|\d{4}[年/-]\d{1,2})');
  static final _ascii = RegExp(r'[A-Za-z0-9]');

  String join(String a, String b) {
    if (a.isNotEmpty && b.isNotEmpty && _ascii.hasMatch(a[a.length - 1]) && _ascii.hasMatch(b[0])) {
      return '$a $b';
    }
    return a + b;
  }

  Future<List<Msg>> ocrOne(String path) async {
    final bytes = await File(path).readAsBytes();
    final im = img.decodeImage(bytes);
    if (im == null) return [];
    final rt = await rec.processImage(InputImage.fromFilePath(path));
    final W = im.width.toDouble(), H = im.height.toDouble();
    final top = H * topCut, bot = H * (1 - botCut);

    // 背景色 = 聊天区域里最常见的颜色
    final counts = <int, int>{};
    final rep = <int, List<int>>{};
    for (double y = top; y < bot; y += H / 80) {
      for (double x = 0; x < W; x += W / 40) {
        final c = px(im, x, y);
        final k = (c[0] >> 4) << 8 | (c[1] >> 4) << 4 | (c[2] >> 4);
        counts[k] = (counts[k] ?? 0) + 1;
        rep[k] = c;
      }
    }
    if (counts.isEmpty) return [];
    final bgK = counts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    final bg = rep[bgK]!;

    final lines = <Line>[];
    for (final b in rt.blocks) {
      for (final l in b.lines) {
        final r = l.boundingBox;
        final t = l.text.trim();
        if (t.isEmpty) continue;
        if (r.top < top || r.bottom > bot) continue; // 顶部/底部界面 或 被截断的行
        if (isQuote(t)) continue; // Soul 的“引用回复”小字
        var c = px(im, r.left - 8, r.center.dy);
        if (dist(c, bg) < 25) c = px(im, r.right + 8, r.center.dy);
        lines.add(Line(t, r, c));
      }
    }
    lines.sort((a, b) => a.r.top.compareTo(b.r.top));

    // 气泡颜色聚类
    final cents = <List<int>>[];
    final cnt = <int>[];
    final sx = <double>[];
    final cl = <Line, int>{};
    for (final l in lines) {
      if (dist(l.c, bg) < 25) continue;
      int k = -1;
      for (int i = 0; i < cents.length; i++) {
        if (dist(cents[i], l.c) < 40) {
          k = i;
          break;
        }
      }
      if (k < 0) {
        cents.add(l.c);
        cnt.add(0);
        sx.add(0);
        k = cents.length - 1;
      }
      cnt[k]++;
      sx[k] += l.r.center.dx / W;
      cl[l] = k;
    }
    final order = List.generate(cents.length, (i) => i)..sort((a, b) => cnt[b].compareTo(cnt[a]));
    if (order.length >= 2 && cnt[order[1]] >= 1) {
      final a = order[0], b = order[1];
      final ax = sx[a] / cnt[a], bx = sx[b] / cnt[b];
      if ((ax - bx).abs() > 0.08) {
        meC = ax > bx ? cents[a] : cents[b];
        otC = ax > bx ? cents[b] : cents[a];
      }
    }

    final kept = <Line>[];
    for (final l in lines) {
      final cx = l.r.center.dx / W, w = l.r.width / W;
      if (dist(l.c, bg) < 25) {
        // 不在气泡里：只保留居中的时间
        if ((cx - 0.5).abs() < 0.12 && w < 0.5 && _timeRe.hasMatch(l.t)) {
          l.s = 'sys';
          kept.add(l);
        }
        continue;
      }
      if (meC != null && otC != null) {
        final dm = dist(l.c, meC!), dO = dist(l.c, otC!);
        if (min(dm, dO) > 60) continue; // 表情包/图片里的字
        l.s = dm < dO ? 'me' : 'other';
      } else {
        l.s = cx > 0.5 ? 'me' : 'other';
      }
      kept.add(l);
    }

    // 同一个气泡里的多行合并
    final out = <Msg>[];
    Line? prev;
    for (final l in kept) {
      if (prev != null &&
          out.isNotEmpty &&
          out.last.s == l.s &&
          l.s != 'sys' &&
          l.r.top - prev.r.bottom < prev.r.height * 0.9 &&
          dist(l.c, prev.c) < 40) {
        out.last.t = join(out.last.t, l.t);
      } else {
        out.add(Msg(l.s, l.t, y: l.r.top));
      }
      prev = l;
    }

    // ===== 找出聊天里互相发的图片，存成缩略图 =====
    try {
      final c = max(8, (W / 54).round());
      final gw = (W / c).floor(), gh = (H / c).floor();
      final busyC = List<bool>.filled(gw * gh, false);
      final txt = kept.map((l) => l.r.inflate(c * 0.6)).toList();
      for (int gy = 0; gy < gh; gy++) {
        final y0 = gy * c.toDouble();
        if (y0 < top || y0 + c > bot) continue;
        for (int gx = 0; gx < gw; gx++) {
          final x0 = gx * c.toDouble();
          if (x0 < W * 0.17 || x0 + c > W * 0.83) continue; // 头像那一列
          final cellR = Rect.fromLTWH(x0, y0, c.toDouble(), c.toDouble());
          if (txt.any((r) => r.overlaps(cellR))) continue;
          final ls = <double>[];
          for (int sy = 0; sy < 3; sy++) {
            for (int sx = 0; sx < 3; sx++) {
              final p = px(im, x0 + c * (sx + 0.5) / 3, y0 + c * (sy + 0.5) / 3);
              ls.add((p[0] + p[1] + p[2]) / 3);
            }
          }
          final mean = ls.reduce((a, b) => a + b) / ls.length;
          final varr = ls.map((v) => (v - mean) * (v - mean)).reduce((a, b) => a + b) / ls.length;
          if (varr > 120) busyC[gy * gw + gx] = true;
        }
      }
      final seen = List<bool>.filled(gw * gh, false);
      final dir = await getTemporaryDirectory();
      int k = 0;
      for (int s0 = 0; s0 < gw * gh; s0++) {
        if (!busyC[s0] || seen[s0]) continue;
        final st = [s0];
        seen[s0] = true;
        int n = 0, x0 = 1 << 30, x1 = -1, y0 = 1 << 30, y1 = -1;
        while (st.isNotEmpty) {
          final cc = st.removeLast();
          final cx = cc % gw, cy = cc ~/ gw;
          n++;
          x0 = min(x0, cx); x1 = max(x1, cx); y0 = min(y0, cy); y1 = max(y1, cy);
          for (int dy = -2; dy <= 2; dy++) {
            for (int dx = -2; dx <= 2; dx++) {
              final nx = cx + dx, ny = cy + dy;
              if (nx < 0 || ny < 0 || nx >= gw || ny >= gh) continue;
              final ni = ny * gw + nx;
              if (busyC[ni] && !seen[ni]) { seen[ni] = true; st.add(ni); }
            }
          }
        }
        final bx0 = x0 * c.toDouble(), bx1 = (x1 + 1) * c.toDouble(), by0 = y0 * c.toDouble(), by1 = (y1 + 1) * c.toDouble();
        final bw = bx1 - bx0, bh = by1 - by0;
        if (bw < W * 0.15 || bh < H * 0.06) continue;
        if (by0 < top + c || by1 > bot - c) continue; // 被截断的图片，等下一帧完整的
        if (n / ((x1 - x0 + 1) * (y1 - y0 + 1)) < 0.6) continue; // 只是文字气泡
        final box = Rect.fromLTRB(bx0, by0, bx1, by1);
        if (kept.any((l) => box.contains(l.r.center))) continue; // 文字气泡，不是图片
        final crop = img.copyCrop(im, x: bx0.toInt(), y: by0.toInt(), width: bw.toInt(), height: bh.toInt());
        final th = img.copyResize(crop, width: min(360, crop.width));
        final small = img.copyResize(crop, width: 8, height: 8);
        final sig = <int>[];
        for (int yy = 0; yy < 8; yy++) {
          for (int xx = 0; xx < 8; xx++) {
            final p = small.getPixel(xx, yy);
            sig.add(((p.r + p.g + p.b) / 3).round());
          }
        }
        final path = '${dir.path}/img_${DateTime.now().microsecondsSinceEpoch}_$k.jpg';
        k++;
        await File(path).writeAsBytes(img.encodeJpg(th, quality: 80));
        out.add(Msg(box.center.dx / W > 0.5 ? 'me' : 'other', '[图片]', y: by0, img: path, iw: th.width, ih: th.height, sig: sig));
      }
      out.sort((a, b) => a.y.compareTo(b.y));
    } catch (_) {}
    return out;
  }

  String norm(String t) => t.replaceAll(RegExp(r'[\s，。,.!！?？~～、…:：;；"“”‘’()（）\[\]【】]'), '');

  bool similar(String a, String b) {
    a = norm(a);
    b = norm(b);
    if (a.isEmpty || b.isEmpty) return false;
    if (a == b) return true;
    final s = a.length < b.length ? a : b, l = a.length < b.length ? b : a;
    if (s.length >= 4 && l.contains(s)) return true;
    int same = 0;
    for (int i = 0; i < min(a.length, b.length); i++) {
      if (a[i] == b[i]) same++;
    }
    return same / max(a.length, b.length) > 0.8;
  }


  bool isQuote(String t) {
    final names = <String>{otherCtl.text.trim(), meCtl.text.trim()}..removeWhere((e) => e.isEmpty || e == '我' || e == '对方');
    for (final n in names) {
      if (t.startsWith('$n:') || t.startsWith('$n：')) return true;
    }
    if (RegExp(r'^[^\s:：]{1,10}\s?[:：]\s?.{2,}').hasMatch(t) && (t.endsWith('...') || t.endsWith('…'))) return true;
    if (RegExp(r'^[A-Za-z0-9_]{2,12}\s?[:：]\s').hasMatch(t)) return true;
    return false;
  }

  int lev(String a, String b) {
    if (a.isEmpty) return b.length;
    if (b.isEmpty) return a.length;
    var prev = List<int>.generate(b.length + 1, (i) => i);
    for (int i = 1; i <= a.length; i++) {
      final cur = List<int>.filled(b.length + 1, 0);
      cur[0] = i;
      for (int j = 1; j <= b.length; j++) {
        cur[j] = [prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)].reduce(min);
      }
      prev = cur;
    }
    return prev[b.length];
  }

  double msim(Msg a, Msg b) {
    if (a.img != null || b.img != null) {
      if (a.sig == null || b.sig == null) return 0;
      int t = 0;
      for (int i = 0; i < 64; i++) {
        t += (a.sig![i] - b.sig![i]).abs();
      }
      return t / 64 < 18 ? 1 : 0;
    }
    return sim(a.t, b.t);
  }

  double sim(String a, String b) {
    a = norm(a);
    b = norm(b);
    if (a.isEmpty || b.isEmpty) return 0;
    if (a == b) return 1;
    final s = a.length < b.length ? a : b, l = a.length < b.length ? b : a;
    if (s.length >= 4 && l.contains(s)) return 0.9;
    return 1 - lev(a, b) / max(a.length, b.length);
  }

  /// 前后两张截图的重叠部分去重
  List<Msg> mergeInto(List<Msg> all, List<Msg> neu) {
    if (all.isEmpty) return [...neu];
    if (neu.isEmpty) return all;
    // 新画面里的每一条，看能不能在最近 40 条里找到“同一条”（允许错别字）
    final win = min(all.length, 40);
    final base = all.length - win;
    int bestStart = -1, bestScore = 0;
    for (int st = base; st < all.length; st++) {
      int score = 0, miss = 0;
      for (int k = 0; st + k < all.length && k < neu.length; k++) {
        final a = all[st + k], b = neu[k];
        if (msim(a, b) >= 0.6 && (a.s == b.s || a.s == 'sys' || b.s == 'sys')) {
          score++;
        } else {
          miss++;
          if (miss > 2) break;
        }
      }
      if (score > bestScore) {
        bestScore = score;
        bestStart = st;
      }
    }
    if (bestStart < 0 || bestScore == 0) return [...all, ...neu];
    // 对齐后：重叠部分取更长/更像正确的版本，剩下的追加
    final overlap = all.length - bestStart;
    final res = [...all];
    int k = 0;
    for (; k < overlap && k < neu.length; k++) {
      final a = res[bestStart + k], b = neu[k];
      if (msim(a, b) >= 0.6 && norm(b.t).length > norm(a.t).length) a.t = b.t;
    }
    // 跳过新画面里和已有内容重复的条目
    for (; k < neu.length; k++) {
      final b = neu[k];
      final dup = res.sublist(max(0, res.length - 8)).any((a) => a.s == b.s && msim(a, b) >= 0.75);
      if (!dup) res.add(b);
    }
    return res;
  }

  /// 最后再清一遍：相隔不远的重复消息去掉
  List<Msg> finalClean(List<Msg> all) {
    final out = <Msg>[];
    for (final m in all) {
      final recent = out.sublist(max(0, out.length - 12));
      final dupIdx = recent.indexWhere((a) => a.s == m.s && msim(a, m) >= 0.8);
      if (dupIdx >= 0) {
        final a = recent[dupIdx];
        if (norm(m.t).length > norm(a.t).length) a.t = m.t;
        continue;
      }
      out.add(m);
    }
    return out;
  }

  Future<void> run() async {
    if (files.isEmpty) return;
    setState(() {
      busy = true;
      meC = null;
      otC = null;
    });
    try {
      var all = <Msg>[];
      for (int i = 0; i < files.length; i++) {
        setState(() => prog = '正在识别第 ${i + 1} / ${files.length} 张…');
        all = mergeInto(all, await ocrOne(files[i].path));
      }
      setState(() {
        msgs = finalClean(all);
        prog = '完成：共 ${msgs.length} 条。点名字可切换“我/对方”，点文字可修改。';
      });
    } catch (e) {
      setState(() => prog = '出错了：$e');
    }
    setState(() => busy = false);
  }

  String nm(String s) => s == 'me'
      ? (meCtl.text.isEmpty ? '我' : meCtl.text)
      : s == 'other'
          ? (otherCtl.text.isEmpty ? '对方' : otherCtl.text)
          : '';

  String plain() => msgs.map((m) => m.s == 'sys' ? '—— ${m.t} ——' : '${nm(m.s)}：${m.t}').join('\n');

  String esc(String t) => t.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

  String fname(String ext) {
    final d = DateTime.now();
    return '聊天记录_${otherCtl.text}_${d.month}${d.day}_${d.hour}${d.minute}.$ext';
  }


  Future<void> shareDocx() async {
    final arc = Archive();
    void addS(String n, String s) {
      final b = utf8.encode(s);
      arc.addFile(ArchiveFile(n, b.length, b));
    }

    String run(String t, {bool b = false, String? color, int? size}) =>
        '<w:r><w:rPr><w:rFonts w:eastAsia="微软雅黑"/>${b ? '<w:b/>' : ''}${color != null ? '<w:color w:val="$color"/>' : ''}${size != null ? '<w:sz w:val="$size"/>' : ''}</w:rPr><w:t xml:space="preserve">${esc(t)}</w:t></w:r>';
    final body = StringBuffer();
    final rels = StringBuffer();
    body.write('<w:p>${run('与${otherCtl.text}的聊天记录', b: true, size: 32)}</w:p>');
    body.write('<w:p>${run('由截图整理，共 ${msgs.length} 条 · ${DateTime.now().toString().substring(0, 16)}', color: '888888', size: 18)}</w:p>');
    int n = 0;
    for (final mm in msgs) {
      if (mm.s == 'sys') {
        body.write('<w:p><w:pPr><w:jc w:val="center"/></w:pPr>${run(mm.t, color: '888888', size: 18)}</w:p>');
        continue;
      }
      final who = run('${nm(mm.s)}：', b: true, color: mm.s == 'me' ? '7B3FA0' : '333333');
      if (mm.img != null && File(mm.img!).existsSync()) {
        n++;
        final bytes = await File(mm.img!).readAsBytes();
        arc.addFile(ArchiveFile('word/media/image$n.jpg', bytes.length, bytes));
        rels.write('<Relationship Id="rImg$n" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image$n.jpg"/>');
        int cx = 1828800; // 宽 5 厘米
        int cy = (cx * mm.ih / max(mm.iw, 1)).round();
        if (cy > 2743200) {
          cx = (cx * 2743200 / cy).round();
          cy = 2743200;
        }
        body.write('<w:p>$who</w:p><w:p><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="$cx" cy="$cy"/><wp:docPr id="$n" name="Picture $n"/><a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:nvPicPr><pic:cNvPr id="$n" name="image$n.jpg"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="rImg$n"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>');
      } else {
        body.write('<w:p>$who${run(mm.t)}</w:p>');
      }
    }
    addS('[Content_Types].xml', '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="jpg" ContentType="image/jpeg"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>');
    addS('_rels/.rels', '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>');
    addS('word/_rels/document.xml.rels', '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">$rels</Relationships>');
    addS('word/document.xml', '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"><w:body>$body<w:sectPr/></w:body></w:document>');
    final data = ZipEncoder().encode(arc)!;
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/${fname('docx')}');
    await f.writeAsBytes(data);
    await Share.shareXFiles([XFile(f.path)], text: '聊天记录');
  }

  Future<void> share(String ext) async {
    if (msgs.isEmpty) return;
    if (ext == 'doc') {
      await shareDocx();
      return;
    }
    String content;
    if (ext == 'txt') {
      content = '\uFEFF${plain()}';
    } else {
      final b = StringBuffer();
      for (final m in msgs) {
        if (m.s == 'sys') {
          b.write('<p style="text-align:center;color:#888;font-size:10pt">${esc(m.t)}</p>');
        } else {
          b.write('<p><b style="color:${m.s == 'me' ? '#7b3fa0' : '#333'}">${esc(nm(m.s))}：</b>${esc(m.t)}</p>');
        }
      }
      content = '\uFEFF<html xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:w="urn:schemas-microsoft-com:office:word"><head><meta charset="utf-8"></head><body style="font-family:微软雅黑;font-size:11pt"><h2>与${esc(otherCtl.text)}的聊天记录</h2><p style="color:#888;font-size:9pt">由截图整理，共 ${msgs.length} 条 · ${DateTime.now()}</p>$b</body></html>';
    }
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/${fname(ext)}');
    await f.writeAsString(content);
    await Share.shareXFiles([XFile(f.path)], text: '聊天记录');
  }


  Future<void> shareImagesZip() async {
    if (files.isEmpty) return;
    setState(() => prog = '正在打包 ${files.length} 张图片…');
    final dir = await getTemporaryDirectory();
    final d = DateTime.now();
    final path = '${dir.path}/聊天截图_${otherCtl.text}_${d.month}${d.day}_${d.hour}${d.minute}.zip';
    final enc = ZipFileEncoder();
    enc.create(path);
    for (int i = 0; i < files.length; i++) {
      await enc.addFile(File(files[i].path), '${(i + 1).toString().padLeft(3, '0')}.jpg');
    }
    await enc.close();
    setState(() => prog = '已打包 ${files.length} 张，选择保存位置或发送。');
    await Share.shareXFiles([XFile(path)], text: '聊天截图');
  }

  Future<void> copyAll() async {
    await Clipboard.setData(ClipboardData(text: plain()));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制，可直接粘贴给 AI')));
  }

  Future<void> edit(int i) async {
    final c = TextEditingController(text: msgs[i].t);
    final r = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('修改文字'),
        content: TextField(controller: c, maxLines: null, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, c.text), child: const Text('确定')),
        ],
      ),
    );
    if (r != null) setState(() => msgs[i].t = r);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('聊天截图转文档'),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.ios_share),
            onSelected: (v) => v == 'copy' ? copyAll() : v == 'zip' ? shareImagesZip() : share(v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'doc', child: Text('导出 Word')),
              PopupMenuItem(value: 'txt', child: Text('导出 TXT')),
              PopupMenuItem(value: 'copy', child: Text('复制全部文字')),
              PopupMenuItem(value: 'zip', child: Text('打包下载全部截图')),
            ],
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          FilledButton.icon(
            onPressed: busy ? null : pickVideo,
            icon: const Icon(Icons.videocam),
            label: const Text('① 导入录屏视频（推荐）'),
          ),
          const Text('先在 Soul 里打开手机录屏，从开始那句慢慢往下划到结束那句，每划一屏停一下。', style: TextStyle(fontSize: 12, color: Colors.grey)),
          const SizedBox(height: 6),
          OutlinedButton.icon(
            onPressed: busy ? null : pick,
            icon: const Icon(Icons.photo_library),
            label: Text(files.isEmpty ? '或者：选择聊天截图（按先后顺序点选）' : '继续添加截图（已有 ${files.length} 张）'),
          ),
          if (files.isNotEmpty)
            SizedBox(
              height: 130,
              child: ReorderableListView(
                scrollDirection: Axis.horizontal,
                onReorder: (o, n) => setState(() {
                  if (n > o) n--;
                  files.insert(n, files.removeAt(o));
                }),
                children: [
                  for (int i = 0; i < files.length; i++)
                    Padding(
                      key: ValueKey(files[i].path + i.toString()),
                      padding: const EdgeInsets.all(4),
                      child: Stack(children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: Image.file(File(files[i].path), width: 64, height: 120, fit: BoxFit.cover),
                        ),
                        Positioned(
                          left: 2,
                          top: 2,
                          child: CircleAvatar(radius: 10, child: Text('${i + 1}', style: const TextStyle(fontSize: 11))),
                        ),
                        Positioned(
                          right: 0,
                          top: 0,
                          child: GestureDetector(
                            onTap: () => setState(() => files.removeAt(i)),
                            child: const Icon(Icons.cancel, size: 20, color: Colors.redAccent),
                          ),
                        ),
                      ]),
                    ),
                ],
              ),
            ),
          if (files.isNotEmpty)
            Row(children: [
              const Expanded(child: Text('长按缩略图拖动可调整顺序', style: TextStyle(fontSize: 12, color: Colors.grey))),
              TextButton.icon(onPressed: busy ? null : shareImagesZip, icon: const Icon(Icons.archive, size: 18), label: const Text('打包下载截图')),
              TextButton(onPressed: busy ? null : () => setState(() { files = []; msgs = []; prog = ''; }), child: const Text('清空')),
            ]),
          const SizedBox(height: 8),
          Row(children: [
            const Text('聊天软件：'),
            ChoiceChip(label: const Text('Soul'), selected: preset == 'Soul', onSelected: (_) => setPreset('Soul')),
            const SizedBox(width: 8),
            ChoiceChip(label: const Text('微信/QQ'), selected: preset == '微信', onSelected: (_) => setPreset('微信')),
          ]),
          Row(children: [
            Expanded(child: TextField(controller: otherCtl, decoration: const InputDecoration(labelText: '对方名字'), onChanged: (_) => setState(() {}))),
            const SizedBox(width: 12),
            Expanded(child: TextField(controller: meCtl, decoration: const InputDecoration(labelText: '我的名字'), onChanged: (_) => setState(() {}))),
          ]),
          ExpansionTile(
            title: const Text('识别范围（识别不准时再调）', style: TextStyle(fontSize: 14)),
            children: [
              Row(children: [
                const Text('忽略顶部'),
                Expanded(child: Slider(value: topCut, min: 0, max: 0.4, onChanged: (v) => setState(() => topCut = v))),
                Text('${(topCut * 100).round()}%'),
              ]),
              Row(children: [
                const Text('忽略底部'),
                Expanded(child: Slider(value: botCut, min: 0, max: 0.4, onChanged: (v) => setState(() => botCut = v))),
                Text('${(botCut * 100).round()}%'),
              ]),
            ],
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: busy || files.isEmpty ? null : run,
            child: Padding(padding: const EdgeInsets.all(12), child: Text(busy ? '识别中…' : '② 开始识别', style: const TextStyle(fontSize: 16))),
          ),
          if (prog.isNotEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(prog)),
          if (busy) const LinearProgressIndicator(),
          const Divider(),
          for (int i = 0; i < msgs.length; i++) _bubble(i, cs),
          if (msgs.isNotEmpty)
            Wrap(spacing: 8, children: [
              FilledButton(onPressed: () => share('doc'), child: const Text('导出 Word')),
              OutlinedButton(onPressed: () => share('txt'), child: const Text('导出 TXT')),
              OutlinedButton(onPressed: copyAll, child: const Text('复制全部')),
            ]),
          const SizedBox(height: 40),
        ],
      ),
    );
  }

  Widget _bubble(int i, ColorScheme cs) {
    final m = msgs[i];
    if (m.s == 'sys') {
      return Center(
        child: GestureDetector(
          onTap: () => edit(i),
          onLongPress: () => setState(() => msgs.removeAt(i)),
          child: Padding(padding: const EdgeInsets.all(6), child: Text(m.t, style: const TextStyle(color: Colors.grey, fontSize: 12))),
        ),
      );
    }
    final me = m.s == 'me';
    final who = GestureDetector(
      onTap: () => setState(() => m.s = me ? 'other' : 'me'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(color: me ? cs.primaryContainer : Colors.grey.shade300, borderRadius: BorderRadius.circular(6)),
        child: Text(nm(m.s), style: const TextStyle(fontSize: 12)),
      ),
    );
    final bub = Flexible(
      child: GestureDetector(
        onTap: m.img != null ? null : () => edit(i),
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 6),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: me ? cs.primaryContainer.withOpacity(0.6) : Colors.white,
            border: Border.all(color: Colors.grey.shade300),
            borderRadius: BorderRadius.circular(10),
          ),
          child: m.img != null
              ? ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.file(File(m.img!), width: 150))
              : Text(m.t, style: const TextStyle(fontSize: 15)),
        ),
      ),
    );
    final del = IconButton(icon: const Icon(Icons.close, size: 16, color: Colors.redAccent), onPressed: () => setState(() => msgs.removeAt(i)));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: me ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: me ? [del, bub, who] : [who, bub, del],
      ),
    );
  }
}
