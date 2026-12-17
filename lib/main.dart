import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:onnxruntime/onnxruntime.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

const appVer = 'v15';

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

/// 一条最终消息
class Msg {
  String s; // me / other / sys
  String t;
  String kind; // text / img / sys / gap
  String? quote; // 引用卡片内容
  String? img; // 图片缩略图
  int iw, ih;
  String? crop; // 原图里这个气泡的截图（核对用）
  bool flag; // 需要核对
  String why;
  double y;
  String raw = ''; // 识别原文（修改不会覆盖）
  List<String> more = []; // 同一条里并排的其他图片
  Set<int> srcs = {}; // 在哪几张截图里出现过（不保存）
  int src = -1; // 来自第几张截图
  double fx0 = 0, fx1 = 0, fy0 = 0, fy1 = 0; // 在那张截图里的位置
  String? caption; // 图片里的文字
  Msg(this.s, this.t,
      {this.kind = 'text', this.quote, this.img, this.iw = 0, this.ih = 0, this.crop, this.flag = false, this.why = '', this.y = 0});
  Map<String, dynamic> toJson() =>
      {'s': s, 't': t, 'more': more, 'raw': raw, 'src': src, 'fr': [fx0, fx1, fy0, fy1], 'cap': caption, 'k': kind, 'q': quote, 'img': img, 'iw': iw, 'ih': ih, 'crop': crop, 'f': flag, 'w': why};
  static Msg fromJson(Map<String, dynamic> j) => Msg(j['s'] ?? 'other', j['t'] ?? '',
      kind: j['k'] ?? (j['img'] != null ? 'img' : (j['s'] == 'sys' ? 'sys' : 'text')),
      quote: j['q'],
      img: j['img'],
      iw: j['iw'] ?? 0,
      ih: j['ih'] ?? 0,
      crop: j['crop'],
      flag: j['f'] ?? false,
      why: j['w'] ?? '')
    ..raw = j['raw'] ?? (j['t'] ?? '')
    ..caption = j['cap']
    ..more = List<String>.from(j['more'] ?? [])
    ..src = j['src'] ?? -1
    ..fx0 = ((j['fr'] ?? [0, 0, 0, 0])[0] as num).toDouble()
    ..fx1 = ((j['fr'] ?? [0, 0, 0, 0])[1] as num).toDouble()
    ..fy0 = ((j['fr'] ?? [0, 0, 0, 0])[2] as num).toDouble()
    ..fy1 = ((j['fr'] ?? [0, 0, 0, 0])[3] as num).toDouble();
}

/// 某一帧里看到的一条消息
class Obs {
  String kind; // text / img / sys
  String side;
  int sure; // 0 不确定 1 按颜色 2 按头像
  double y0, y1; // 坐标都除以截图宽度
  String text;
  String? quote;
  String? crop;
  String? img;
  int iw = 0, ih = 0;
  bool truncTop = false, truncBot = false;
  bool stripped = false;
  bool noBubble = false;
  double x0 = 0, x1 = 1;
  int src = -1;
  double fy0 = 0, fy1 = 0;
  String note = '';
  String? caption;
  List<String> more = [];
  bool bare = false; // 没有文字的小块（可能是表情，也可能是界面碎片）
  Obs(this.kind, this.side, this.y0, this.y1, {this.sure = 0, this.text = ''});
  double get cy => (y0 + y1) / 2;
  bool get trunc => truncTop || truncBot;
}

class Clu {
  final String kind;
  double y0, y1, x0, x1;
  bool hasFull = false;
  bool drift = false;
  final List<Obs> obs = [];
  Clu(this.kind, this.y0, this.y1, this.x0, this.x1);
  double get cy => (y0 + y1) / 2;
  void add(Obs o) {
    obs.add(o);
    if (!o.trunc && !hasFull) {
      y0 = o.y0;
      y1 = o.y1;
      hasFull = true;
    }
  }
}

class Blob {
  double x0, x1, y0, y1, fill, dom;
  List<int> col;
  int n;
  String k = '';
  bool truncTop = false, truncBot = false;
  String side = 'other';
  int sure = 0;
  final List<TL> lines = [];
  final List<TL> qlines = [];
  Blob(this.x0, this.x1, this.y0, this.y1, this.fill, this.dom, this.col, this.n);
  double get w => x1 - x0;
  double get h => y1 - y0;
}

class TL {
  final String t;
  double conf = 1;
  final double x0, x1, y0, y1;
  TL(this.t, this.x0, this.x1, this.y0, this.y1);
  double get h => y1 - y0;
  double get w => x1 - x0;
  double get cx => (x0 + x1) / 2;
  double get cy => (y0 + y1) / 2;
}

class FrameRes {
  final List<Obs> obs;
  final List<Float64List> rows;
  final int topRow, botRow;
  final double g;
  final double top, bot;
  FrameRes(this.obs, this.rows, this.topRow, this.botRow, this.g, this.top, this.bot);
}

int dist(List<int> a, List<int> b) => (a[0] - b[0]).abs() + (a[1] - b[1]).abs() + (a[2] - b[2]).abs();

int cjkCount(String t) => RegExp(r'[\u4e00-\u9fff]').allMatches(t).length;

const _t2sPairs =
    '題题謝谢鮮鲜來来們们這这個个說说話话會会對对時时麼么為为沒没嗎吗還还過过點点樣样發发見见現现開开關关實实愛爱歡欢學学東东車车長长門门問问間间聽听讓让認认識识覺觉給给錢钱號号買买賣卖頭头處处應应經经機机電电氣气歲岁幾几邊边遠远後后動动種种體体隻只讀读寫写幫帮嘆叹誤误臉脸帶带夢梦飛飞雲云劃划畫画餅饼層层傳传準准術术適适選选鐘钟鳥鸟魚鱼馬马紅红綠绿藍蓝黃黄葉叶誰谁詞词讚赞戀恋婦妇鬧闹劇剧鏡镜濾滤禮礼願愿盡尽將将從从歸归壓压稱称興兴戲戏慣惯條条細细終终結结線线練练鍛锻煉炼輕轻鬆松隨随區区廣广場场塊块壞坏夠够豐丰慮虑戰战擇择據据數数變变藥药醫医護护試试錯错難难雙双靈灵須须顯显驚惊麵面謂谓協协寶宝貝贝親亲聯联網网絡络條条辦办務务員员義义險险幣币價价貨货資资滿满歷历';
final Map<String, String> _t2s = () {
  final m = <String, String>{};
  final r = _t2sPairs.runes.toList();
  for (int i = 0; i + 1 < r.length; i += 2) {
    m[String.fromCharCode(r[i])] = String.fromCharCode(r[i + 1]);
  }
  return m;
}();

String cleanText(String t) {
  t = t.replaceAll('\n', '');
  final sb = StringBuffer();
  for (final r in t.runes) {
    final ch = String.fromCharCode(r);
    sb.write(_t2s[ch] ?? ch);
  }
  t = sb.toString();
  t = t.replaceAll('カ', '力').replaceAll('ロ', '口').replaceAll('●', '[表情]');
  t = t.replaceAll(RegExp(r'^[|丨｜\s]+'), '').replaceAll(RegExp(r'[|丨｜\s]+$'), '');
  return t.trim();
}

String norm(String t) => t.replaceAll(RegExp(r'[\s，。,.!！?？~～、…:：;；"“”‘’()（）\[\]【】|]'), '');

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

double sim(String a, String b) {
  a = norm(a);
  b = norm(b);
  if (a.isEmpty || b.isEmpty) return 0;
  if (a == b) return 1;
  final s = a.length < b.length ? a : b, l = a.length < b.length ? b : a;
  if (s.length >= 4 && l.contains(s)) return 0.9;
  return 1 - lev(a, b) / max(a.length, b.length);
}

final _timeRe = RegExp(r'^(\d{1,2}[:：]\d{2}|昨天|前天|今天|星期.|周.|上午|下午|晚上|凌晨|中午|\d{1,2}月\d{1,2}日|\d{4}[年/-]\d{1,2})');
final _quotePre = RegExp(r'^[^\s:：]{1,10}\s?[:：]');
final _ascii = RegExp(r'[A-Za-z0-9]');

String joinT(String a, String b) {
  if (a.isNotEmpty && b.isNotEmpty && _ascii.hasMatch(a[a.length - 1]) && _ascii.hasMatch(b[0])) return '$a $b';
  return a + b;
}

String joinLines(List<TL> ls) {
  ls.sort((a, b) => (a.y0 - b.y0).abs() < a.h * 0.5 ? a.x0.compareTo(b.x0) : a.y0.compareTo(b.y0));
  var s = '';
  for (final l in ls) {
    s = joinT(s, l.t.trim());
  }
  return s;
}

/// 估算两帧之间往上滚动了多少（单位：截图宽度）
List<double> estShift(FrameRes a, FrameRes b) {
  final rt = max(a.topRow, b.topRow);
  final rb = min(min(a.botRow, b.botRow), min(a.rows.length, b.rows.length));
  final n = rb - rt;
  if (n < 10) return [0, 0, 99];
  double bestE = 1e9;
  int bestS = 0;
  final minOv = max(6, (n * 0.12).round());
  for (int s = 0; s <= n - minOv; s++) {
    double e = 0;
    int cnt = 0;
    for (int r = rt; r + s < rb; r++) {
      final ra = a.rows[r + s], rr = b.rows[r];
      for (int c = 0; c < 32; c++) {
        e += (ra[c] - rr[c]).abs();
      }
      cnt++;
    }
    e = e / (cnt * 32);
    if (e < bestE - 0.05) {
      bestE = e;
      bestS = s;
    }
  }
  final ok = bestE < 12;
  return [ok ? bestS * b.g : n * b.g, ok ? 1.0 : 0.0, bestE];
}

/// 百度 PaddleOCR（PP-OCRv4 中文识别模型），在手机本地运行
class Paddle {
  OrtSession? sess;
  String? inName;
  List<String> chars = [];
  String err = '';
  bool get ok => sess != null;

  Future<void> load() async {
    try {
      OrtEnv.instance.init();
      final keys = await rootBundle.loadString('assets/ppocr_keys_v1.txt');
      chars = ['', ...keys.split('\n').map((s) => s.replaceAll('\r', '')).where((s) => s.isNotEmpty), ' '];
      final raw = await rootBundle.load('assets/rec.onnx');
      final opt = OrtSessionOptions()..setIntraOpNumThreads(4);
      sess = OrtSession.fromBuffer(raw.buffer.asUint8List(), opt);
      inName = sess!.inputNames.first;
    } catch (e) {
      err = '$e';
      sess = null;
    }
  }

  /// 认一行字，返回 [文字, 平均把握]
  List<Object>? read(img.Image src, int x, int y, int w, int h) {
    if (sess == null || w < 4 || h < 4) return null;
    try {
      final crop = img.copyCrop(src, x: x, y: y, width: w, height: h);
      const H = 48;
      int nw = (crop.width * H / crop.height).ceil();
      nw = nw.clamp(16, 1600);
      final rs = img.copyResize(crop, width: nw, height: H, interpolation: img.Interpolation.cubic);
      final W = ((nw + 7) ~/ 8) * 8;
      final data = Float32List(3 * H * W);
      for (int yy = 0; yy < H; yy++) {
        for (int xx = 0; xx < nw; xx++) {
          final p = rs.getPixel(xx, yy);
          final i = yy * W + xx;
          data[i] = (p.b / 255 - 0.5) / 0.5; // 模型按 BGR 训练
          data[H * W + i] = (p.g / 255 - 0.5) / 0.5;
          data[2 * H * W + i] = (p.r / 255 - 0.5) / 0.5;
        }
      }
      final t = OrtValueTensor.createTensorWithDataList(data, [1, 3, H, W]);
      final ro = OrtRunOptions();
      final out = sess!.run(ro, {inName!: t});
      final v = out[0]!.value as List;
      final steps = v[0] as List;
      final sb = StringBuffer();
      int prev = 0;
      double ps = 0;
      int pn = 0;
      for (final s in steps) {
        final row = s as List;
        int bi = 0;
        double bv = -1;
        for (int c = 0; c < row.length; c++) {
          final x = (row[c] as num).toDouble();
          if (x > bv) {
            bv = x;
            bi = c;
          }
        }
        if (bi != 0 && bi != prev && bi < chars.length) {
          sb.write(chars[bi]);
          ps += bv;
          pn++;
        }
        prev = bi;
      }
      t.release();
      ro.release();
      for (final o in out) {
        o?.release();
      }
      return [sb.toString(), pn == 0 ? 0.0 : ps / pn];
    } catch (e) {
      err = '$e';
      return null;
    }
  }
}

final paddle = Paddle();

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
  String preset = '自动';
  double topCut = 0.17, botCut = 0.16; // 只用于录屏取帧时判断画面有没有动
  List<double>? meCol, otCol; // 自动学到的“我/对方”气泡颜色
  bool onlyFlag = false, showOrig = true;
  bool fine = true; // 精细识别：每个气泡放大后再认一次
  final scroll = ScrollController();
  int doneN = 0; // 前多少张截图已经识别过
  String purpose = '存档'; // 存档 / 给AI分析 / 留证据
  final otherCtl = TextEditingController(text: '对方');
  final meCtl = TextEditingController(text: '我');
  final rec = TextRecognizer(script: TextRecognitionScript.chinese);

  // ===== 保存记录：关掉 app 也不丢 =====
  String? curId;
  Future<Directory> rootDir() async {
    final d = Directory('${(await getApplicationDocumentsDirectory()).path}/records');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  Future<void> saveRecord() async {
    if (files.isEmpty && msgs.isEmpty) return;
    final root = await rootDir();
    curId ??= DateTime.now().millisecondsSinceEpoch.toString();
    final dir = Directory('${root.path}/$curId');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    // 截图、图片缩略图搬到永久目录
    String keep(String p) {
      if (p.startsWith(dir.path)) return p;
      final f = File(p);
      if (!f.existsSync()) return p;
      final np = '${dir.path}/${p.split('/').last}';
      if (!File(np).existsSync()) f.copySync(np);
      return np;
    }
    files = files.map((f) => XFile(keep(f.path))).toList();
    for (final mm in msgs) {
      if (mm.img != null) mm.img = keep(mm.img!);
      if (mm.crop != null) mm.crop = keep(mm.crop!);
    }
    final j = {
      'name': otherCtl.text,
      'me': meCtl.text,
      'preset': preset,
      'top': topCut,
      'bot': botCut,
      'time': DateTime.now().toString().substring(0, 16),
      'files': files.map((f) => f.path).toList(),
      'done': doneN,
      'msgs': msgs.map((x) => x.toJson()).toList(),
    };
    await File('${dir.path}/record.json').writeAsString(jsonEncode(j));
  }

  Future<List<Map<String, dynamic>>> listRecords() async {
    final root = await rootDir();
    final res = <Map<String, dynamic>>[];
    for (final e in root.listSync().whereType<Directory>()) {
      final f = File('${e.path}/record.json');
      if (!f.existsSync()) continue;
      try {
        final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        j['id'] = e.path.split('/').last;
        res.add(j);
      } catch (_) {}
    }
    res.sort((a, b) => (b['id'] as String).compareTo(a['id'] as String));
    return res;
  }

  void loadRecord(Map<String, dynamic> j) {
    setState(() {
      curId = j['id'];
      doneN = j['done'] ?? (((j['msgs'] ?? []) as List).isNotEmpty ? ((j['files'] ?? []) as List).length : 0);
      otherCtl.text = j['name'] ?? '对方';
      meCtl.text = j['me'] ?? '我';
      preset = j['preset'] ?? 'Soul';
      topCut = (j['top'] ?? 0.17).toDouble();
      botCut = (j['bot'] ?? 0.30).toDouble();
      files = ((j['files'] ?? []) as List).map((p) => XFile(p as String)).where((f) => File(f.path).existsSync()).toList();
      msgs = ((j['msgs'] ?? []) as List).map((x) => Msg.fromJson(Map<String, dynamic>.from(x))).toList();
      prog = '已打开记录：${j['time']}，共 ${msgs.length} 条（截图 ${files.length} 张，可直接导出或重新识别）';
    });
  }

  Future<void> showHistory() async {
    final list = await listRecords();
    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => ListView(
          children: [
            const ListTile(title: Text('历史记录', style: TextStyle(fontWeight: FontWeight.bold))),
            if (list.isEmpty) const ListTile(title: Text('还没有记录')),
            for (final j in list)
              ListTile(
                leading: const Icon(Icons.description),
                title: Text('与${j['name']}的聊天 · ${(j['msgs'] as List).length} 条'),
                subtitle: Text('${j['time']} · 截图 ${(j['files'] as List).length} 张'),
                onTap: () {
                  Navigator.pop(ctx);
                  loadRecord(j);
                },
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    final root = await rootDir();
                    final dd = Directory('${root.path}/${j['id']}');
                    if (dd.existsSync()) dd.deleteSync(recursive: true);
                    if (curId == j['id']) curId = null;
                    list.remove(j);
                    setS(() {});
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    paddle.load().then((_) {
      if (mounted) setState(() => prog = paddle.ok ? '识别引擎：PaddleOCR（本地）已就绪' : '高精度引擎没加载上，改用备用引擎：${paddle.err}');
    });
    listRecords().then((l) {
      if (l.isNotEmpty && mounted) loadRecord(l.first); // 打开时自动恢复上次的记录
    });
  }


  @override
  void dispose() {
    rec.close();
    super.dispose();
  }

  /// 已有内容时，问一下：接着上次，还是新建一段
  Future<bool> askContinue() async {
    if (files.isEmpty && msgs.isEmpty) return true;
    final r = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('当前已有一段记录'),
        content: Text('现在有 ${files.length} 张截图、${countMsgs()} 条消息。新导入的内容要怎么处理？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'new'), child: const Text('新建一段')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'add'), child: const Text('接在后面')),
        ],
      ),
    );
    if (r == null) return false;
    if (r == 'new') {
      setState(() {
        files = [];
        msgs = [];
        doneN = 0;
        curId = null;
        prog = '已新建，旧记录在“历史”里。';
      });
    }
    return true;
  }

  Future<void> pick() async {
    if (!await askContinue()) return;
    final list = await ImagePicker().pickMultiImage();
    if (list.isEmpty) return;
    if (files.isEmpty) curId = null;
    setState(() => files = [...files, ...list]);
    await saveRecord();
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
    if (!await askContinue()) return;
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
      if (files.isEmpty) curId = null;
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
      await saveRecord();
    } catch (e) {
      setState(() => prog = '视频处理出错：$e');
    }
    setState(() => busy = false);
  }


  void learnCol(List<double>? cur, List<int> c, void Function(List<double>) set) {
    if (cur == null) {
      set(c.map((e) => e.toDouble()).toList());
    } else {
      set([for (int k = 0; k < 3; k++) cur[k] * 0.8 + c[k] * 0.2]);
    }
  }

  double cdist(List<double> a, List<int> b) => (a[0] - b[0]).abs() + (a[1] - b[1]).abs() + (a[2] - b[2]).abs();

  /// 分析一帧：找聊天区域、头像、气泡、图片，再把文字放进对应的气泡
  Future<FrameRes?> analyzeFrame(String path, int idx, String tmp) async {
    final im0 = img.decodeImage(await File(path).readAsBytes());
    if (im0 == null) return null;
    final im = im0.numChannels == 3 ? im0 : im0.convert(numChannels: 3);
    final W = im.width, H = im.height;
    final px = im.getBytes(order: img.ChannelOrder.rgb);
    List<int> at(int x, int y) {
      x = x.clamp(0, W - 1);
      y = y.clamp(0, H - 1);
      final i = (y * W + x) * 3;
      return [px[i], px[i + 1], px[i + 2]];
    }

    const gw = 180;
    final G = W / gw;
    final gh = (H / G).floor();
    final N = gw * gh;
    final cr = Uint8List(N), cg = Uint8List(N), cb = Uint8List(N);
    final q = Int32List(N);
    for (int gy = 0; gy < gh; gy++) {
      for (int gx = 0; gx < gw; gx++) {
        final c = at((gx * G + G / 2).toInt(), (gy * G + G / 2).toInt());
        final i = gy * gw + gx;
        cr[i] = c[0];
        cg[i] = c[1];
        cb[i] = c[2];
        q[i] = (c[0] >> 4) << 8 | (c[1] >> 4) << 4 | (c[2] >> 4);
      }
    }
    // 背景色
    final hist = <int, int>{};
    for (int gy = (gh * 0.3).toInt(); gy < (gh * 0.8).toInt(); gy++) {
      for (int gx = 0; gx < gw; gx++) {
        final k = q[gy * gw + gx];
        hist[k] = (hist[k] ?? 0) + 1;
      }
    }
    if (hist.isEmpty) return null;
    final bgk = hist.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    double sr = 0, sg = 0, sb2 = 0;
    int sn = 0;
    for (int i = 0; i < N; i++) {
      if (q[i] == bgk) {
        sr += cr[i];
        sg += cg[i];
        sb2 += cb[i];
        sn++;
      }
    }
    final bg = [sr ~/ sn, sg ~/ sn, sb2 ~/ sn];
    final nb = Uint8List(N);
    for (int i = 0; i < N; i++) {
      if ((cr[i] - bg[0]).abs() + (cg[i] - bg[1]).abs() + (cb[i] - bg[2]).abs() > 30) nb[i] = 1;
    }
    // 连通区域
    final lab = Int32List(N)..fillRange(0, N, -1);
    final blobs = <Blob>[];
    final st = <int>[];
    int id = 0;
    for (int s0 = 0; s0 < N; s0++) {
      if (nb[s0] == 0 || lab[s0] >= 0) continue;
      int x0 = 1 << 30, x1 = -1, y0 = 1 << 30, y1 = -1, n = 0;
      final cnt = <int, int>{};
      st.add(s0);
      lab[s0] = id;
      while (st.isNotEmpty) {
        final c = st.removeLast();
        final cx = c % gw, cy = c ~/ gw;
        n++;
        if (cx < x0) x0 = cx;
        if (cx > x1) x1 = cx;
        if (cy < y0) y0 = cy;
        if (cy > y1) y1 = cy;
        cnt[q[c]] = (cnt[q[c]] ?? 0) + 1;
        if (cx > 0 && nb[c - 1] == 1 && lab[c - 1] < 0) {
          lab[c - 1] = id;
          st.add(c - 1);
        }
        if (cx < gw - 1 && nb[c + 1] == 1 && lab[c + 1] < 0) {
          lab[c + 1] = id;
          st.add(c + 1);
        }
        if (cy > 0 && nb[c - gw] == 1 && lab[c - gw] < 0) {
          lab[c - gw] = id;
          st.add(c - gw);
        }
        if (cy < gh - 1 && nb[c + gw] == 1 && lab[c + gw] < 0) {
          lab[c + gw] = id;
          st.add(c + gw);
        }
      }
      id++;
      if (n < 12) continue;
      final dk = cnt.entries.reduce((a, b) => a.value >= b.value ? a : b);
      final col = [(dk.key >> 8) * 16 + 8, ((dk.key >> 4) & 15) * 16 + 8, (dk.key & 15) * 16 + 8];
      blobs.add(Blob(x0 / gw, (x1 + 1) / gw, y0 * G / W, (y1 + 1) * G / W, n / ((x1 - x0 + 1) * (y1 - y0 + 1)),
          dk.value / n, col, n));
    }
    // 自动找聊天区域上下边界（标题栏/横幅/快捷按钮/输入框）
    final hn = H / W;
    double top = 0, bot = hn;
    bool tf = false, bf = false;
    for (final b in blobs) {
      if (b.w > 0.7 && b.y1 < 0.35 * hn) {
        top = max(top, b.y1);
        tf = true;
      }
      if (b.w > 0.7 && b.y0 > 0.6 * hn) {
        bot = min(bot, b.y0);
        bf = true;
      }
    }
    final low = blobs.where((b) => b.y0 > 0.6 * hn && b.w > 0.1 && b.w < 0.5).toList();
    for (final b in low) {
      final row = low.where((o) => (o.y0 - b.y0).abs() < 0.012 && (o.h - b.h).abs() < 0.02).length;
      if (row >= 3) {
        bot = min(bot, b.y0);
        bf = true;
      }
    }
    if (!tf) top = 0.1 * hn;
    if (!bf) bot = 0.9 * hn;

    // 头像、气泡、图片
    final av = <Blob>[], units = <Blob>[];
    for (final b in blobs) {
      if (b.y1 <= top || b.y0 >= bot) continue;
      final asp = b.w / max(b.h, 1e-6);
      if (((b.x0 < 0.08 && b.x1 < 0.22) || (b.x1 > 0.92 && b.x0 > 0.78)) && asp > 0.6 && asp < 1.6) {
        av.add(b);
        continue;
      }
      if (b.w < 0.04 || b.h < 0.02) continue;
      if (b.dom >= 0.4 && b.fill >= 0.75) {
        b.k = 'txt';
      } else if (b.h >= 0.05 && b.w >= 0.08) {
        b.k = 'img';
      } else {
        continue;
      }
      b.truncTop = b.y0 <= top + 0.012;
      b.truncBot = b.y1 >= bot - 0.012;
      units.add(b);
    }

    // 文字识别
    final rt = await rec.processImage(InputImage.fromFilePath(path));
    final lines = <TL>[];
    for (final b in rt.blocks) {
      for (final l in b.lines) {
        final r = l.boundingBox;
        final t = l.text.trim();
        if (t.isEmpty) continue;
        lines.add(TL(t, r.left / W, r.right / W, r.top / W, r.bottom / W));
      }
    }
    // 用 PaddleOCR 把每一行重新认一遍（ML Kit 只负责找出字在哪里）
    if (paddle.ok) {
      for (int li = 0; li < lines.length; li++) {
        final l = lines[li];
        if (l.cy < top || l.cy > bot) continue;
        final ph = ((l.y1 - l.y0) * W * 0.15).round() + 2;
        final x0 = max(0, (l.x0 * W).round() - ph), y0 = max(0, (l.y0 * W).round() - ph);
        final x1 = min(W, (l.x1 * W).round() + ph), y1 = min(H, (l.y1 * W).round() + ph);
        final r = paddle.read(im, x0, y0, x1 - x0, y1 - y0);
        if (r == null) continue;
        final pt = (r[0] as String).trim();
        final conf = r[1] as double;
        if (pt.isEmpty) continue;
        // 把握大、长度合理才替换
        final a = norm(pt).length, b = norm(l.t).length;
        if (conf >= 0.6 && a >= b * 0.6 && a <= b * 1.6 + 2) {
          lines[li] = TL(pt, l.x0, l.x1, l.y0, l.y1)..conf = conf;
        } else {
          lines[li] = TL(l.t, l.x0, l.x1, l.y0, l.y1)..conf = min(conf, 0.5);
        }
      }
    }
    final outside = <TL>[];
    for (final l in lines) {
      if (l.cy < top || l.cy > bot) continue;
      Blob? host;
      for (final u in units) {
        if (l.cx >= u.x0 - 0.01 && l.cx <= u.x1 + 0.01 && l.cy >= u.y0 - 0.005 && l.cy <= u.y1 + 0.005) {
          host = u;
          break;
        }
      }
      if (host == null) {
        outside.add(l);
      } else {
        host.lines.add(l);
      }
    }
    // 被当成图片、但里面全是字的，其实是文字气泡
    for (final u in units.where((u) => u.k == 'img')) {
      double a = 0;
      for (final l in u.lines) {
        a += l.w * l.h;
      }
      if (u.dom >= 0.25 && a / (u.w * u.h) > 0.25 && cjkCount(u.lines.map((l) => l.t).join()) >= 2) u.k = 'txt';
    }
    // 引用卡片：颜色接近背景的块，或者里面是“名字: ……”
    for (final u in units) {
      if (u.k != 'txt' && u.k != 'img') continue;
      final qs = u.lines.where((l) => _quotePre.hasMatch(cleanText(l.t))).length;
      if ((dist(u.col, bg) < 45 && u.lines.isNotEmpty) || (u.lines.isNotEmpty && qs == u.lines.length) || (u.k == 'img' && qs > 0)) {
        u.k = 'quote';
      }
    }
    // 不是聊天图片的：头像那一列、小圆点、太小的碎片
    for (final u in units) {
      if (u.k == 'img' && (u.x1 < 0.2 || u.x0 > 0.8 || u.h < 0.08 || u.w < 0.12)) u.k = 'junk';
    }
    for (final qu in units.where((u) => u.k == 'quote')) {
      Blob? par;
      double best = 1e9;
      for (final u in units.where((u) => u.k == 'txt' || u.k == 'img')) {
        final gap = qu.y0 - u.y1;
        if (gap > -0.01 && gap < 0.09 && qu.x1 > u.x0 - 0.06 && qu.x0 < u.x1 + 0.06 && gap < best) {
          best = gap;
          par = u;
        }
      }
      if (par != null) par.qlines.addAll(qu.lines);
    }
    units.removeWhere((u) => u.k == 'quote' || u.k == 'junk');
    final hs = units.where((u) => u.k == 'txt').expand((u) => u.lines).map((l) => l.h).toList()..sort();
    final mh = hs.isEmpty ? 0.035 : hs[hs.length ~/ 2];

    // 判断谁说的：先看头像，再看学到的颜色，最后看左右留白
    for (final u in units) {
      final l = av.any((a) => a.x0 < 0.5 && (a.y0 - u.y0).abs() < 0.06);
      final r = av.any((a) => a.x0 > 0.5 && (a.y0 - u.y0).abs() < 0.06);
      if (l != r) {
        u.side = l ? 'other' : 'me';
        u.sure = 2;
        if (u.k == 'txt') {
          if (u.side == 'me') {
            learnCol(meCol, u.col, (v) => meCol = v);
          } else {
            learnCol(otCol, u.col, (v) => otCol = v);
          }
        }
      }
    }
    for (final u in units.where((u) => u.sure == 0)) {
      if (u.k == 'txt' && meCol != null && otCol != null && cdist(meCol!, [otCol![0].round(), otCol![1].round(), otCol![2].round()]) > 60) {
        u.side = cdist(meCol!, u.col) < cdist(otCol!, u.col) ? 'me' : 'other';
        u.sure = 1;
      } else {
        u.side = u.x0 < 1 - u.x1 ? 'other' : 'me';
      }
    }

    final obs = <Obs>[];
    // 气泡外的文字：时间、系统提示、引用卡片
    for (final l in outside) {
      final t = cleanText(l.t);
      if (t.isEmpty) continue;
      final centered = (l.cx - 0.5).abs() < 0.12 && l.x0 > 0.12 && l.x1 < 0.88;
      final tm = RegExp(r'^(.{0,4}?)\s?(\d{1,2}[:：]\d{2})$').firstMatch(t);
      if (centered && ((_timeRe.hasMatch(t) && t.length <= 22) || tm != null)) {
        final o = Obs('sys', 'sys', l.y0, l.y1, text: t);
        if (!_timeRe.hasMatch(t)) o.note = '时间前缀没认出（可能是“昨天”），请核对';
        obs.add(o);
        continue;
      }
      Blob? par;
      double best = 1e9;
      for (final u in units.where((u) => u.k == 'txt' || u.k == 'img')) {
        final gap = l.y0 - u.y1;
        if (gap > -0.01 && gap < 0.09 && l.x1 > u.x0 - 0.06 && l.x0 < u.x1 + 0.06 && gap < best) {
          best = gap;
          par = u;
        }
      }
      final card = dist(at((l.x0 * W - W * 0.012).toInt(), (l.cy * W).toInt()), bg);
      final isQ = _quotePre.hasMatch(t) || (card > 8 && card < 90);
      if (par != null && (isQ || l.h < mh * 0.85)) {
        par.qlines.add(l);
        continue;
      }
      if (isQ) continue; // 引用卡片但这一帧没看到它属于哪条，别的帧会补上
      if (centered) {
        obs.add(Obs('sys', 'sys', l.y0, l.y1, text: '[平台提示] $t'));
        continue;
      }
      final nt = norm(t);
      if (l.h >= mh * 0.8 && nt.length >= 2 && cjkCount(t) / nt.length >= 0.6) {
        final o = Obs('text', l.x0 < 1 - l.x1 ? 'other' : 'me', l.y0, l.y1, text: t);
        o.noBubble = true;
        o.x0 = l.x0;
        o.x1 = l.x1;
        obs.add(o);
      }
    }

    // 气泡和图片
    int k = 0;
    final stamp = DateTime.now().microsecondsSinceEpoch;
    for (final u in units) {
      final ux0 = max(0, (u.x0 * W).floor() - 4), uy0 = max(0, (u.y0 * W).floor() - 4);
      final qy1 = u.qlines.isEmpty ? u.y1 : max(u.y1, u.qlines.map((l) => l.y1).reduce(max) + 0.01);
      final ux1 = min(W, (u.x1 * W).ceil() + 4), uy1 = min(H, (qy1 * W).ceil() + 4);
      if (ux1 - ux0 < 8 || uy1 - uy0 < 8) continue;
      if (u.k == 'txt') {
        // 表情：只在气泡里面、每行文字的末尾找颜色鲜艳的小图案
        final em = mh * W;
        final inR = u.x1 * W - em * 0.2;
        final mk = <TL>[];
        bool anyEmoji = false;
        for (final l in u.lines) {
          int colorful = 0;
          final rx0 = max(u.x0 * W + em * 0.2, l.x1 * W - em * 1.1), rx1 = min(inR, l.x1 * W + em * 1.3);
          final ry0 = l.y0 * W + 2, ry1 = l.y1 * W - 2;
          for (double y = ry0; y < ry1; y += 2) {
            for (double x = rx0; x < rx1; x += 2) {
              final c = at(x.toInt(), y.toInt());
              final sat = c.reduce(max) - c.reduce(min);
              if (sat > 100 && dist(c, u.col) > 150 && dist(c, bg) > 150) colorful++;
            }
          }
          final hit = colorful > em * em * 0.06;
          anyEmoji = anyEmoji || hit;
          mk.add(hit ? TL('${l.t}\u0001', l.x0, l.x1, l.y0, l.y1) : l);
        }
        var t = cleanText(joinLines(mk));
        final before = t;
        t = t.replaceAll(RegExp(r'[A-Za-z0-9@€©®°•·色]{0,3}\u0001'), '[表情]');
        final stripped = anyEmoji && before.replaceAll('\u0001', '[表情]') != t;
        bool bare = false;
        if (u.lines.isEmpty) {
          // 没认出字的小块：太小的是界面圆点之类，直接丢掉
          if (u.w < 0.08 || u.h < 0.03) continue;
          t = '[表情]';
          bare = true;
        }
        // 精细识别：把这个气泡单独裁出来放大 2 倍再认一次
        if (fine && !paddle.ok && !bare && !u.truncTop && !u.truncBot) {
          try {
            final bx = max(0, (u.x0 * W).floor()), by = max(0, (u.y0 * W).floor());
            final bw2 = min(W - bx, (u.w * W).ceil()), bh2 = min(H - by, (u.h * W).ceil());
            final bc = img.copyCrop(im, x: bx, y: by, width: bw2, height: bh2);
            final pad = img.Image(width: bw2 * 2 + 80, height: bh2 * 2 + 80);
            img.fill(pad, color: img.ColorRgb8(u.col[0], u.col[1], u.col[2]));
            img.compositeImage(pad, img.copyResize(bc, width: bw2 * 2, height: bh2 * 2, interpolation: img.Interpolation.cubic), dstX: 40, dstY: 40);
            final fp = '$tmp/fine_${stamp}_${idx}_$k.png';
            await File(fp).writeAsBytes(img.encodePng(pad));
            final rr = await rec.processImage(InputImage.fromFilePath(fp));
            final fl = <TL>[];
            for (final b in rr.blocks) {
              for (final l in b.lines) {
                final r = l.boundingBox;
                fl.add(TL(l.text, r.left / pad.width, r.right / pad.width, r.top / pad.width, r.bottom / pad.width));
              }
            }
            var ft = cleanText(joinLines(fl));
            if (anyEmoji) ft = ft.replaceAll(RegExp(r'[A-Za-z0-9@€©®°•·色]{1,3}$'), '') + (t.endsWith('[表情]') ? '[表情]' : '');
            if (cjkCount(ft) >= cjkCount(t) * 0.8 && norm(ft).length >= norm(t).length * 0.8 && norm(ft).length <= norm(t).length * 1.3 + 2) t = ft;
          } catch (_) {}
        }
        final o = Obs('text', u.side, u.y0, u.y1, sure: u.sure, text: t);
        o.bare = bare;
        if (u.lines.any((l) => l.conf < 0.85)) o.note = '有字认得没把握';
        o.truncTop = u.truncTop;
        o.truncBot = u.truncBot;
        o.stripped = stripped;
        o.x0 = u.x0;
        o.x1 = u.x1;
        if (u.qlines.isNotEmpty) o.quote = cleanText(joinLines(u.qlines));
        final crop = img.copyCrop(im, x: ux0, y: uy0, width: ux1 - ux0, height: uy1 - uy0);
        final small = crop.width > 480 ? img.copyResize(crop, width: 480) : crop;
        final cp = '$tmp/crop_${stamp}_${idx}_$k.jpg';
        k++;
        await File(cp).writeAsBytes(img.encodeJpg(small, quality: 75));
        o.crop = cp;
        obs.add(o);
      } else {
        final bx0 = (u.x0 * W).toInt(), by0 = (u.y0 * W).toInt();
        final bw = min(W - bx0, (u.w * W).toInt()), bh = min(H - by0, (u.h * W).toInt());
        if (bw < 8 || bh < 8) continue;
        final crop = img.copyCrop(im, x: bx0, y: by0, width: bw, height: bh);
        final th = crop.width > 360 ? img.copyResize(crop, width: 360) : crop;
        final p = '$tmp/img_${stamp}_${idx}_$k.jpg';
        k++;
        await File(p).writeAsBytes(img.encodeJpg(th, quality: 80));
        final o = Obs('img', u.side, u.y0, u.y1, sure: u.sure, text: '[图片]');
        o.x0 = u.x0;
        o.x1 = u.x1;
        final cap = cleanText(joinLines(u.lines));
        if (cjkCount(cap) >= 2) o.caption = cap;
        o.truncTop = u.truncTop;
        o.truncBot = u.truncBot;
        o.img = p;
        o.crop = p;
        o.iw = th.width;
        o.ih = th.height;
        if (u.qlines.isNotEmpty) o.quote = cleanText(joinLines(u.qlines));
        obs.add(o);
      }
    }

    // 同一个人并排发的几张图（例如两只猫的贴图）合成一条
    final ims = obs.where((o) => o.kind == 'img').toList()..sort((a, b) => a.x0.compareTo(b.x0));
    for (int a = 0; a < ims.length; a++) {
      final A = ims[a];
      if (A.img == null) continue;
      for (int b = a + 1; b < ims.length; b++) {
        final B = ims[b];
        if (B.img == null || B.side != A.side) continue;
        final ov = min(A.y1, B.y1) - max(A.y0, B.y0);
        if (ov > 0.5 * min(A.y1 - A.y0, B.y1 - B.y0)) {
          A.more.add(B.img!);
          A.x1 = max(A.x1, B.x1);
          A.y0 = min(A.y0, B.y0);
          A.y1 = max(A.y1, B.y1);
          A.truncTop = A.truncTop || B.truncTop;
          A.truncBot = A.truncBot || B.truncBot;
          B.img = null;
        }
      }
    }
    obs.removeWhere((o) => o.kind == 'img' && o.img == null);

    // 每一行的亮度特征，用来算两帧之间滚动了多少
    final rows = <Float64List>[];
    for (int gy = 0; gy < gh; gy++) {
      final r = Float64List(32);
      for (int c = 0; c < 32; c++) {
        double s = 0;
        int n = 0;
        for (int gx = c * gw ~/ 32; gx < (c + 1) * gw ~/ 32; gx++) {
          final i = gy * gw + gx;
          s += (cr[i] + cg[i] + cb[i]) / 3;
          n++;
        }
        r[c] = n == 0 ? 0 : s / n;
      }
      rows.add(r);
    }
    final g = G / W;
    return FrameRes(obs, rows, (top / g).ceil(), (bot / g).floor(), g, top, bot);
  }

  double obsDist(Obs o, Clu c) {
    if (o.truncBot && !o.truncTop) return (o.y0 - c.y0).abs();
    if (o.truncTop && !o.truncBot) return (o.y1 - c.y1).abs();
    return (o.cy - c.cy).abs();
  }

  Clu? findClu(List<Clu> clus, Obs o, {bool allowText = true}) {
    Clu? best;
    double bd = 1e9;
    final from = max(0, clus.length - 60);
    for (int i = from; i < clus.length; i++) {
      final c = clus[i];
      if (c.kind != o.kind) continue;
      final ov = min(c.x1, o.x1) - max(c.x0, o.x0);
      if (ov < 0.3 * min(c.x1 - c.x0, o.x1 - o.x0)) continue;
      if (o.kind == 'text') {
        final ok = c.obs.any((x) =>
            x.trunc || o.trunc || (x.bare && o.bare) || (norm(x.text).length < 2 && norm(o.text).length < 2) || sim(x.text, o.text) >= 0.5);
        if (!ok) continue;
      }
      if (o.sure == 2 && c.obs.any((x) => x.sure == 2 && x.side != o.side)) continue;
      final d = obsDist(o, c);
      if (d < bd) {
        bd = d;
        best = c;
      }
    }
    if (best != null && bd < 0.035) return best;
    if (!allowText || o.kind == 'img') return null;
    for (int i = clus.length - 1; i >= from; i--) {
      final c = clus[i];
      if (c.kind != o.kind || (c.cy - o.cy).abs() > 0.2) continue;
      if (sim(c.obs.first.text, o.text) >= 0.8 && norm(o.text).length >= 3) {
        c.drift = true;
        return c;
      }
    }
    return null;
  }

  Msg finalize(Clu c) {
    final full = c.obs.where((o) => !o.trunc).toList();
    final use = full.isNotEmpty ? full : c.obs;
    final why = <String>[];
    // 谁说的：头像 > 颜色 > 留白
    int me = 0, ot = 0;
    for (final o in c.obs) {
      final w = o.sure == 2 ? 4 : (o.sure == 1 ? 2 : 1);
      if (o.side == 'me') me += w;
      if (o.side == 'other') ot += w;
    }
    final side = c.kind == 'sys' ? 'sys' : (me >= ot ? 'me' : 'other');
    if (c.kind != 'sys' && c.obs.every((o) => o.sure == 0)) why.add('谁说的不确定');
    if (c.kind != 'sys' && me > 0 && ot > 0) why.add('不同画面判断的说话人不一致');
    // 文字：多帧投票
    final votes = <String, int>{};
    final rep = <String, Obs>{};
    for (final o in use) {
      final k = norm(o.text);
      votes[k] = (votes[k] ?? 0) + 1;
      rep.putIfAbsent(k, () => o);
    }
    final ks = votes.keys.toList()
      ..sort((a, b) => votes[b] != votes[a] ? votes[b]!.compareTo(votes[a]!) : b.length.compareTo(a.length));
    final bestO = rep[ks.first]!;
    if (c.kind == 'text' && use.length >= 2 && votes[ks.first]! / use.length < 0.6) why.add('几帧读出来不一样');
    if (full.isEmpty && c.kind != 'sys') why.add('只截到一部分，可能不完整');
    if (c.obs.any((o) => o.noBubble)) why.add('没找到气泡');
    if (c.obs.any((o) => o.stripped)) why.add('含表情，已去掉误认的字');
    if (c.drift) why.add('位置对不上，按文字合并');
    for (final n in c.obs.map((o) => o.note).where((n) => n.isNotEmpty).toSet()) {
      why.add(n);
    }
    final qv = <String, int>{};
    for (final o in c.obs) {
      if (o.quote != null && o.quote!.isNotEmpty) qv[o.quote!] = (qv[o.quote!] ?? 0) + 1;
    }
    String? quote;
    if (qv.isNotEmpty) quote = qv.keys.reduce((a, b) => norm(b).length > norm(a).length ? b : a); // 取最完整的那份
    final imgO = c.kind == 'img' ? (full.isNotEmpty ? full.first : c.obs.first) : null;
    return Msg(side, bestO.text,
        kind: c.kind,
        quote: quote,
        img: imgO?.img,
        iw: imgO?.iw ?? 0,
        ih: imgO?.ih ?? 0,
        crop: bestO.crop,
        flag: why.isNotEmpty,
        why: why.join('；'),
        y: c.cy)
      ..raw = bestO.text
      ..src = bestO.src
      ..fx0 = bestO.x0
      ..fx1 = bestO.x1
      ..fy0 = bestO.fy0
      ..fy1 = bestO.fy1
      ..caption = c.obs.map((o) => o.caption).firstWhere((x) => x != null, orElse: () => null)
      ..more = imgO?.more ?? []
      ..srcs = c.obs.map((o) => o.src).toSet();
  }

  Future<void> run({bool all = false}) async {
    if (files.isEmpty) return;
    final inc = !all && doneN > 0 && doneN < files.length && msgs.isNotEmpty;
    final start = inc ? max(0, doneN - 3) : 0; // 往前多带 3 张，用来和旧内容接上
    setState(() {
      busy = true;
      meCol = null;
      otCol = null;
    });
    try {
      final tmp = (await getTemporaryDirectory()).path;
      final clus = <Clu>[];
      final gaps = <Msg>[];
      double off = 0;
      FrameRes? prev;
      for (int i = start; i < files.length; i++) {
        setState(() => prog = '正在分析第 ${i + 1} / ${files.length} 张…${inc ? '（只识别新增的）' : ''}');
        final fr = await analyzeFrame(files[i].path, i, tmp);
        if (fr == null) continue;
        if (prev != null) {
          final r = estShift(prev, fr);
          var o2 = off + r[0];
          // 试着对齐：看新画面里有没有消息能和已有的对上
          int matched = 0;
          for (final o in fr.obs) {
            final t = Obs(o.kind, o.side, o.y0 + o2, o.y1 + o2, text: o.text);
            t.truncTop = o.truncTop;
            t.truncBot = o.truncBot;
            t.x0 = o.x0;
            t.x1 = o.x1;
            if (findClu(clus, t) != null) matched++;
          }
          final bad = r[1] < 0.5 || (matched == 0 && prev.obs.isNotEmpty && fr.obs.isNotEmpty);
          if (bad) {
            final last = clus.isEmpty ? off : clus.map((c) => c.y1).reduce(max);
            o2 = last + 0.02 - fr.top;
            gaps.add(Msg('sys', '⚠ 第 $i 张和第 ${i + 1} 张之间画面接不上，中间可能漏了消息，请对照录屏检查',
                kind: 'gap', flag: true, why: '画面不连续', y: last + 0.01)
              ..src = -2);
          }
          off = o2;
        }
        fr.obs.sort((a, b) => a.y0.compareTo(b.y0));
        int anchor = -1;
        for (final o in fr.obs) {
          o.src = i;
          o.fy0 = o.y0;
          o.fy1 = o.y1;
          o.y0 += off;
          o.y1 += off;
          final c = findClu(clus, o);
          if (c != null) {
            c.add(o);
            final ci = clus.indexOf(c);
            if (ci > anchor) anchor = ci;
          } else {
            final nc = Clu(o.kind, o.y0, o.y1, o.x0, o.x1);
            nc.add(o);
            // 放在这一帧里它上面那条消息的后面，保证顺序和画面一致
            int pos = anchor + 1;
            if (anchor < 0) {
              pos = clus.indexWhere((x) => x.cy > nc.cy);
              if (pos < 0) pos = clus.length;
            }
            clus.insert(pos, nc);
            anchor = pos;
          }
        }
        for (final g in gaps.where((g) => g.src == -2)) {
          g.src = clus.length; // 记住断档出现在第几条之后
        }
        prev = fr;
      }
      // 只在一帧里出现、又没有文字的小块，多半是界面碎片，丢掉
      final keep = <Clu>[];
      final gapAt = <int, List<Msg>>{};
      for (final g in gaps) {
        gapAt.putIfAbsent(g.src, () => []).add(g);
      }
      final res = <Msg>[];
      for (int ci = 0; ci < clus.length; ci++) {
        final c = clus[ci];
        final frames = c.obs.map((o) => o.src).toSet().length;
        final bare = c.obs.every((o) => o.bare);
        if (!(bare && frames < 2)) {
          keep.add(c);
          res.add(finalize(c));
        }
        for (final g in gapAt[ci + 1] ?? <Msg>[]) {
          res.add(g..src = -1);
        }
      }
      // 相邻重复的时间去掉
      final out = <Msg>[];
      for (final m in res) {
        if (m.kind == 'text' && norm(m.t).length >= 5) {
          int j = -1;
          for (int k = out.length - 1; k >= max(0, out.length - 8); k--) {
            final a = out[k];
            final together = a.srcs.intersection(m.srcs).isNotEmpty; // 同一张截图里同时出现 = 两条不同的消息
            final near = a.srcs.any((p) => m.srcs.any((q) => (p - q).abs() <= 2));
            if (a.kind == 'text' && a.s == m.s && !together && near && sim(a.t, m.t) >= 0.82) {
              j = k;
              break;
            }
          }
          if (j >= 0) {
            final a = out[j];
            if (norm(m.t).length > norm(a.t).length) {
              a.t = m.t;
              a.raw = m.raw;
            }
            a.quote ??= m.quote;
            continue;
          }
        }
        if (m.kind == 'sys' && out.isNotEmpty && out.last.kind == 'sys') {
          final da = RegExp(r'\d{1,2}[:：]\d{2}').stringMatch(out.last.t), db = RegExp(r'\d{1,2}[:：]\d{2}').stringMatch(m.t);
          if (norm(out.last.t) == norm(m.t)) continue;
          if (da != null && da == db) {
            if (!_timeRe.hasMatch(out.last.t) && _timeRe.hasMatch(m.t)) out[out.length - 1] = m;
            continue;
          }
        }
        out.add(m);
      }
      // 截图边缘只露出半截的消息碎片：如果旁边有完整版本，就并进去
      for (int k = out.length - 1; k >= 0; k--) {
        final a = out[k];
        if (a.kind != 'text' || !a.why.contains('只截到一部分')) continue;
        for (int j = max(0, k - 3); j <= min(out.length - 1, k + 3); j++) {
          if (j == k) continue;
          final b = out[j];
          if (b.kind != 'text' || b.s != a.s || b.why.contains('只截到一部分')) continue;
          final na = norm(a.t), nb = norm(b.t);
          if (na.length >= 2 && nb.length > na.length && (nb.contains(na) || sim(na, nb.substring(0, min(nb.length, na.length + 2))) >= 0.6 || sim(na, nb.substring(max(0, nb.length - na.length - 2))) >= 0.6)) {
            b.srcs.addAll(a.srcs);
            out.removeAt(k);
            break;
          }
        }
      }
      // 只露半截、又只在一张截图出现、且很短的乱码碎片丢掉
      out.removeWhere((x) => x.kind == 'text' && x.srcs.length < 2 && x.why.contains('只截到一部分') && cjkCount(x.t) < 2);
      // 两条消息之间孤零零的 [表情]，只在一张截图出现 → 界面碎片
      out.removeWhere((x) => x.kind == 'text' && x.t == '[表情]' && x.srcs.length < 2);
      if (inc) {
        // 只保留新截图里的内容；和旧记录末尾重复的去掉
        final tail = msgs.length > 30 ? msgs.sublist(msgs.length - 30) : msgs;
        final add = <Msg>[];
        for (final x in out) {
          if (x.kind == 'gap') continue;
          if (x.srcs.isNotEmpty && x.srcs.every((s) => s < doneN)) continue; // 完全来自旧截图
          final dup = tail.any((a) => a.kind == x.kind && a.s == x.s && (x.kind == 'sys' ? norm(a.t) == norm(x.t) : (x.kind == 'text' && sim(a.t, x.t) >= 0.85)));
          if (dup && x.srcs.any((s) => s < doneN)) continue;
          add.add(x);
        }
        final merged = [...msgs, Msg('sys', '—— 以下为新导入的内容 ——', kind: 'sys'), ...add];
        setState(() => msgs = merged);
      } else {
        setState(() => msgs = out);
      }
      doneN = files.length;
      await saveRecord();
      final nf = msgs.where((m) => m.flag).length;
      setState(() => prog = '完成：共 ${countMsgs()} 条消息，其中 $nf 处需要核对（标黄）。可以打开“只看待核对”逐条确认。');
    } catch (e) {
      setState(() => prog = '出错了：$e');
    }
    setState(() => busy = false);
  }

  Map<Msg, int> numbers() {
    final r = <Msg, int>{};
    int n = 0;
    for (final x in msgs) {
      if (x.kind == 'text' || x.kind == 'img') r[x] = ++n;
    }
    return r;
  }

  String markdown() {
    final no = numbers();
    final b = StringBuffer();
    b.writeln('# 与${nm('other')}的聊天记录');
    b.writeln();
    b.writeln('（app 版本 $appVer）');
    b.writeln();
    b.writeln('- 参与者：**${nm('me')}**（我，记录整理者）、**${nm('other')}**（对方）');
    b.writeln('- 共 ${countMsgs()} 条消息，按时间先后排列；每条有编号，分析时请引用编号，例如“（#12）”');
    b.writeln('- 标记：`[表情]` 表情符号；`[图片N]` 第 N 张图片；`↳ 引用` 这条消息回复的那句话；`⚠` 识别可能不准');
    b.writeln('- 图片文件在同一个包的 media 文件夹里，[图片N]/[贴图N] 对应 media/N.jpg');
    b.writeln('- 以下为原始聊天转录，未做润色');
    b.writeln();
    int imgN = 0;
    for (final x in msgs) {
      if (x.kind == 'gap') {
        b.writeln('> ⚠ 此处录屏画面不连续，可能缺少消息');
        b.writeln();
        continue;
      }
      if (x.kind == 'sys') {
        b.writeln('*— ${x.t} —*');
        b.writeln();
        continue;
      }
      var t = x.t;
      if (x.kind == 'img') {
        imgN++;
        final ns = [for (int q = 0; q <= x.more.length; q++) imgN + q];
        imgN += x.more.length;
        t = '[${imgLabel(x)}${ns.join('、')}]${x.more.isNotEmpty ? '（${x.more.length + 1} 张并排）' : ''}${x.caption != null ? '（图中文字：${x.caption}）' : ''}';
      }
      b.writeln('**#${no[x]} ${nm(x.s)}**：$t${x.flag ? ' ⚠' : ''}${x.src >= 0 ? ' `[截图${(x.src + 1).toString().padLeft(3, '0')}]`' : ''}');
      if (x.quote != null) b.writeln('> ↳ 引用：${x.quote}');
      b.writeln();
    }
    return b.toString();
  }

  String imgLabel(Msg x) => (x.iw > 0 && x.iw < 200 && x.caption == null) || x.more.isNotEmpty ? '贴图' : '图片';

  int countMsgs() => msgs.where((m) => m.kind == 'text' || m.kind == 'img').length;

  String nm(String s) => s == 'me'
      ? (meCtl.text.isEmpty ? '我' : meCtl.text)
      : s == 'other'
          ? (otherCtl.text.isEmpty ? '对方' : otherCtl.text)
          : '';

  String plain() {
    final b = StringBuffer();
    if (purpose == '给AI分析') {
      b.writeln('【聊天记录】参与者：${nm('me')}（我）、${nm('other')}（对方）。共 ${countMsgs()} 条。');
      b.writeln('说明：[表情]=表情符号，[图片]=对方或我发的图片，↳ 引用=这条消息回复的是哪句话，⚠=识别不确定。');
      b.writeln();
    }
    for (final m in msgs) {
      if (m.kind == 'gap') continue;
      if (m.kind == 'sys') {
        b.writeln('—— ${m.t} ——');
        continue;
      }
      b.writeln('${nm(m.s)}：${m.t}${purpose == '给AI分析' && m.flag ? ' ⚠' : ''}');
      if (m.caption != null) b.writeln('    （图中文字：${m.caption}）');
      if (m.quote != null) b.writeln('    ↳ 引用：${m.quote}');
    }
    return b.toString();
  }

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
    body.write('<w:p>${run('由截图整理（$appVer），共 ${countMsgs()} 条消息 · ${DateTime.now().toString().substring(0, 16)}', color: '888888', size: 18)}</w:p>');
    int n = 0;
    final nos = numbers();
    for (final mm in msgs) {
      if (mm.kind == 'gap') continue;
      if (mm.kind == 'sys') {
        body.write('<w:p><w:pPr><w:jc w:val="center"/></w:pPr>${run(mm.t, color: '888888', size: 18)}</w:p>');
        continue;
      }
      final who = run('#${nos[mm]} ${nm(mm.s)}：', b: true, color: mm.s == 'me' ? '7B3FA0' : '333333');
      if (mm.kind == 'img' && mm.img != null && File(mm.img!).existsSync()) {
        n++;
        for (final extra in mm.more.where((p) => File(p).existsSync())) {
          final eb = await File(extra).readAsBytes();
          final ei = img.decodeImage(eb);
          arc.addFile(ArchiveFile('word/media/image$n.jpg', eb.length, eb));
          rels.write('<Relationship Id="rImg$n" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image$n.jpg"/>');
          const ecx = 1371600;
          final ecy = ei == null ? 1371600 : (ecx * ei.height / max(ei.width, 1)).round();
          body.write('<w:p><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="$ecx" cy="$ecy"/><wp:docPr id="$n" name="Picture $n"/><a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:nvPicPr><pic:cNvPr id="$n" name="image$n.jpg"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="rImg$n"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="$ecx" cy="$ecy"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>');
          n++;
        }
        final bytes = await File(mm.img!).readAsBytes();
        arc.addFile(ArchiveFile('word/media/image$n.jpg', bytes.length, bytes));
        rels.write('<Relationship Id="rImg$n" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image$n.jpg"/>');
        int cx = 1828800;
        int cy = (cx * mm.ih / max(mm.iw, 1)).round();
        if (cy > 2743200) {
          cx = (cx * 2743200 / cy).round();
          cy = 2743200;
        }
        body.write('<w:p>$who</w:p><w:p><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="$cx" cy="$cy"/><wp:docPr id="$n" name="Picture $n"/><a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:nvPicPr><pic:cNvPr id="$n" name="image$n.jpg"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="rImg$n"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>');
      } else {
        body.write('<w:p>$who${run(mm.t)}</w:p>');
        if (purpose == '留证据' && mm.src >= 0) {
          body.write('<w:p>${run('来源：截图 ${(mm.src + 1).toString().padLeft(3, '0')}.jpg', color: '999999', size: 16)}</w:p>');
        }
        if (purpose == '留证据' && mm.crop != null && File(mm.crop!).existsSync()) {
          n++;
          final bytes = await File(mm.crop!).readAsBytes();
          final ci = img.decodeImage(bytes);
          arc.addFile(ArchiveFile('word/media/image$n.jpg', bytes.length, bytes));
          rels.write('<Relationship Id="rImg$n" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image$n.jpg"/>');
          const cx = 2743200;
          final cy = ci == null ? 548640 : (cx * ci.height / max(ci.width, 1)).round();
          body.write('<w:p><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="$cx" cy="$cy"/><wp:docPr id="$n" name="Picture $n"/><a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:nvPicPr><pic:cNvPr id="$n" name="image$n.jpg"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="rImg$n"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>');
          if (mm.raw.isNotEmpty && mm.raw != mm.t) {
            body.write('<w:p>${run('（识别原文：${mm.raw}；已人工修改）', color: '999999', size: 16)}</w:p>');
          }
        }
      }
      if (mm.caption != null) {
        body.write('<w:p><w:pPr><w:ind w:left="480"/></w:pPr>${run('图中文字：${mm.caption}', color: '999999', size: 18)}</w:p>');
      }
      if (mm.quote != null) {
        body.write('<w:p><w:pPr><w:ind w:left="480"/></w:pPr>${run('↳ 引用：${mm.quote}', color: '999999', size: 18)}</w:p>');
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
    if (ext == 'md') {
      final dir = await getTemporaryDirectory();
      final pics = <String>[];
      for (final x in msgs.where((x) => x.kind == 'img' && x.img != null)) {
        pics.add(x.img!);
        pics.addAll(x.more);
      }
      if (pics.isEmpty) {
        final f = File('${dir.path}/${fname('md')}');
        await f.writeAsString(markdown());
        await Share.shareXFiles([XFile(f.path)], text: '聊天记录');
        return;
      }
      // 带图片：打成一个包，Markdown 里的 [图片N] 对应 media/N.jpg，可以一起发给能看图的 AI
      final arc = Archive();
      final mdb = utf8.encode(markdown());
      arc.addFile(ArchiveFile('聊天记录.md', mdb.length, mdb));
      for (int q = 0; q < pics.length; q++) {
        if (!File(pics[q]).existsSync()) continue;
        final b = await File(pics[q]).readAsBytes();
        arc.addFile(ArchiveFile('media/${q + 1}.jpg', b.length, b));
      }
      final f = File('${dir.path}/${fname('zip')}');
      await f.writeAsBytes(ZipEncoder().encode(arc)!);
      await Share.shareXFiles([XFile(f.path)], text: '聊天记录（含图片）');
      return;
    }
    if (ext == 'doc') {
      await shareDocx();
      return;
    }
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/${fname('txt')}');
    await f.writeAsString('\uFEFF${plain()}');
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
    await Clipboard.setData(ClipboardData(text: purpose == '给AI分析' ? markdown() : plain()));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制，可直接粘贴给 AI')));
  }

  Future<void> showFrame(Msg x) async {
    if (x.src < 0 || x.src >= files.length || !File(files[x.src].path).existsSync()) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('找不到这条消息所在的截图')));
      return;
    }
    await showDialog(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(8),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(padding: const EdgeInsets.all(8), child: Text('第 ${x.src + 1} 张截图（红框是这条消息）')),
          Flexible(
            child: SingleChildScrollView(
              child: LayoutBuilder(builder: (c, cons) {
                final w = cons.maxWidth;
                return Stack(children: [
                  Image.file(File(files[x.src].path), width: w, fit: BoxFit.fitWidth),
                  Positioned(
                    left: x.fx0 * w - 4,
                    top: x.fy0 * w - 4,
                    width: (x.fx1 - x.fx0) * w + 8,
                    height: (x.fy1 - x.fy0) * w + 8,
                    child: Container(decoration: BoxDecoration(border: Border.all(color: Colors.red, width: 3))),
                  ),
                ]);
              }),
            ),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ]),
      ),
    );
  }

  void mergeNext(int i) {
    int j = i + 1;
    while (j < msgs.length && (msgs[j].kind == 'sys' || msgs[j].kind == 'gap')) {
      j++;
    }
    if (j >= msgs.length) return;
    setState(() {
      final a = msgs[i], b = msgs[j];
      a.t = joinT(a.t, b.t);
      a.raw = joinT(a.raw, b.raw);
      a.quote ??= b.quote;
      a.flag = a.flag || b.flag;
      msgs.removeAt(j);
    });
    saveRecord();
  }

  Future<void> edit(int i) async {
    final c = TextEditingController(text: msgs[i].t);
    final q = TextEditingController(text: msgs[i].quote ?? '');
    String kind = msgs[i].kind == 'sys' ? (msgs[i].t.startsWith('[平台提示]') ? 'tip' : 'time') : msgs[i].kind;
    final r = await showDialog<List<String>>(
      context: context,
      builder: (_) => StatefulBuilder(builder: (ctx, setS) => AlertDialog(
        title: const Text('修改'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            DropdownButton<String>(
              value: kind,
              isExpanded: true,
              items: const [
                DropdownMenuItem(value: 'text', child: Text('类型：文字消息')),
                DropdownMenuItem(value: 'img', child: Text('类型：图片 / 贴图')),
                DropdownMenuItem(value: 'tip', child: Text('类型：平台提示（不算消息）')),
                DropdownMenuItem(value: 'time', child: Text('类型：时间')),
              ],
              onChanged: (v) => setS(() => kind = v!),
            ),
            Wrap(spacing: 4, children: [
              TextButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    showFrame(msgs[i]);
                  },
                  icon: const Icon(Icons.image_search, size: 18),
                  label: const Text('看整张截图')),
              TextButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    mergeNext(i);
                  },
                  icon: const Icon(Icons.merge, size: 18),
                  label: const Text('和下一条合并')),
            ]),
            if (msgs[i].crop != null && File(msgs[i].crop!).existsSync()) Image.file(File(msgs[i].crop!)),
            const SizedBox(height: 8),
            TextField(controller: c, maxLines: null, autofocus: true, decoration: const InputDecoration(labelText: '内容')),
            if (msgs[i].kind != 'sys') TextField(controller: q, maxLines: null, decoration: const InputDecoration(labelText: '引用（没有就留空）')),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, [c.text, q.text, kind]), child: const Text('确定')),
        ],
      )),
    );
    if (r != null) {
      setState(() {
        var t = r[0];
        final k = r[2];
        if (k == 'tip' || k == 'time') {
          if (k == 'tip' && !t.startsWith('[平台提示]')) t = '[平台提示] $t';
          if (k == 'time') t = t.replaceFirst('[平台提示] ', '');
          msgs[i].kind = 'sys';
          msgs[i].s = 'sys';
        } else {
          if (msgs[i].s == 'sys') msgs[i].s = msgs[i].fx0 < 1 - msgs[i].fx1 ? 'other' : 'me';
          msgs[i].kind = k;
          t = t.replaceFirst('[平台提示] ', '');
        }
        msgs[i].t = t;
        msgs[i].quote = r[1].trim().isEmpty ? null : r[1].trim();
        msgs[i].flag = false;
      });
      saveRecord();
    }
  }

  Future<void> insertAfter(int i) async {
    final c = TextEditingController();
    String side = 'other';
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('在这条后面补一条漏掉的消息'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            SegmentedButton<String>(
              segments: [ButtonSegment(value: 'other', label: Text(nm('other'))), ButtonSegment(value: 'me', label: Text(nm('me')))],
              selected: {side},
              onSelectionChanged: (s) => setS(() => side = s.first),
            ),
            TextField(controller: c, maxLines: null, autofocus: true),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('添加')),
          ],
        ),
      ),
    );
    if (r == true && c.text.trim().isNotEmpty) {
      setState(() => msgs.insert(i + 1, Msg(side, c.text.trim())));
      saveRecord();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final nf = msgs.where((m) => m.flag).length;
    final idx = [for (int i = 0; i < msgs.length; i++) if (!onlyFlag || msgs[i].flag) i];
    final nos = numbers();
    return Scaffold(
      appBar: AppBar(
        title: const Text('聊天截图转文档 $appVer'),
        actions: [
          IconButton(icon: const Icon(Icons.history), tooltip: '历史记录', onPressed: busy ? null : showHistory),
          PopupMenuButton<String>(
            icon: const Icon(Icons.ios_share),
            onSelected: (v) => v == 'copy' ? copyAll() : v == 'zip' ? shareImagesZip() : share(v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'doc', child: Text('导出 Word')),
              PopupMenuItem(value: 'txt', child: Text('导出 TXT')),
              PopupMenuItem(value: 'md', child: Text('导出 Markdown（给 AI）')),
              PopupMenuItem(value: 'copy', child: Text('复制全部文字')),
              PopupMenuItem(value: 'zip', child: Text('打包下载全部截图')),
            ],
          ),
        ],
      ),
      floatingActionButton: Column(mainAxisSize: MainAxisSize.min, children: [
        FloatingActionButton.small(
          heroTag: 'top',
          tooltip: '回到顶部',
          onPressed: () => scroll.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut),
          child: const Icon(Icons.vertical_align_top),
        ),
        const SizedBox(height: 8),
        FloatingActionButton.small(
          heroTag: 'bottom',
          tooltip: '到底部（导出）',
          onPressed: () => scroll.animateTo(scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 300), curve: Curves.easeOut),
          child: const Icon(Icons.vertical_align_bottom),
        ),
      ]),
      body: ListView(
        controller: scroll,
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 120),
        children: [
          FilledButton.icon(
            onPressed: busy ? null : pickVideo,
            icon: const Icon(Icons.videocam),
            label: const Text('① 导入录屏视频（推荐）'),
          ),
          const Text('录屏时每划半屏停稳 1 秒再划，从早到晚往下划。', style: TextStyle(fontSize: 12, color: Colors.grey)),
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
              TextButton.icon(onPressed: busy ? null : shareImagesZip, icon: const Icon(Icons.archive, size: 18), label: const Text('打包截图')),
              TextButton(
                  onPressed: busy
                      ? null
                      : () => setState(() {
                            files = [];
                            msgs = [];
                            prog = '已新建，旧记录在“历史”里。';
                            curId = null;
                            doneN = 0;
                          }),
                  child: const Text('新建')),
            ]),
          Row(children: [
            Expanded(child: TextField(controller: otherCtl, decoration: const InputDecoration(labelText: '对方名字'), onChanged: (_) => setState(() {}))),
            const SizedBox(width: 12),
            Expanded(child: TextField(controller: meCtl, decoration: const InputDecoration(labelText: '我的名字'), onChanged: (_) => setState(() {}))),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            const Text('用途：'),
            for (final p in ['存档', '给AI分析', '留证据'])
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(label: Text(p), selected: purpose == p, onSelected: (_) => setState(() => purpose = p)),
              ),
          ]),
          Text(
              purpose == '存档'
                  ? 'Word 里带聊天图片，适合保存回看'
                  : purpose == '给AI分析'
                      ? '推荐“复制全部”或导出 Markdown：带编号、说话人、引用和图片标记，直接发给 AI；让 AI 引用编号，就能回来查原话'
                      : 'Word 里每条消息下附原图截图；修改过的保留识别原文。建议同时“打包截图”保存原图',
              style: const TextStyle(fontSize: 12, color: Colors.grey)),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('精细识别（每个气泡放大再认一次，更准，慢 2–3 倍）', style: TextStyle(fontSize: 13)),
            value: fine,
            onChanged: (v) => setState(() => fine = v),
          ),
          FilledButton(
            onPressed: busy || files.isEmpty || (doneN >= files.length && msgs.isNotEmpty) ? null : () => run(),
            child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                    busy
                        ? '识别中…'
                        : (doneN > 0 && doneN < files.length && msgs.isNotEmpty)
                            ? '② 只识别新增的 ${files.length - doneN} 张'
                            : (doneN >= files.length && msgs.isNotEmpty ? '已识别完（无新增）' : '② 开始识别'),
                    style: const TextStyle(fontSize: 16))),
          ),
          if (msgs.isNotEmpty && !busy)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(onPressed: () => run(all: true), child: const Text('全部重新识别', style: TextStyle(fontSize: 12))),
            ),
          if (prog.isNotEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(prog)),
          if (busy) const LinearProgressIndicator(),
          if (msgs.isNotEmpty)
            Wrap(spacing: 8, children: [
              FilterChip(label: Text('只看待核对（$nf）'), selected: onlyFlag, onSelected: (v) => setState(() => onlyFlag = v)),
              FilterChip(label: const Text('显示原图对照'), selected: showOrig, onSelected: (v) => setState(() => showOrig = v)),
            ]),
          const Divider(),
          for (final i in idx) _bubble(i, cs, nos[msgs[i]]),
          if (msgs.isNotEmpty)
            Wrap(spacing: 8, children: [
              FilledButton(onPressed: () => share('doc'), child: const Text('导出 Word')),
              if (purpose == '给AI分析')
                FilledButton(onPressed: () => share('md'), child: const Text('导出 Markdown'))
              else
                OutlinedButton(onPressed: () => share('txt'), child: const Text('导出 TXT')),
              OutlinedButton(onPressed: copyAll, child: const Text('复制全部')),
            ]),
          const SizedBox(height: 40),
        ],
      ),
    );
  }

  Widget _bubble(int i, ColorScheme cs, [int? no]) {
    final m = msgs[i];
    final warn = m.flag
        ? Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(child: Text('⚠ ${m.why}', style: const TextStyle(fontSize: 11, color: Colors.orange))),
              TextButton(
                  onPressed: () {
                    setState(() => m.flag = false);
                    saveRecord();
                  },
                  child: const Text('✓ 没问题')),
            ]),
          )
        : const SizedBox.shrink();
    if (m.kind == 'sys' || m.kind == 'gap') {
      return Center(
        child: Column(children: [
          GestureDetector(
            onTap: m.kind == 'gap' ? null : () => edit(i),
            onLongPress: () {
              setState(() => msgs.removeAt(i));
              saveRecord();
            },
            child: Container(
              padding: const EdgeInsets.all(6),
              color: m.kind == 'gap' ? Colors.red.withOpacity(0.1) : null,
              child: Text(m.t, style: TextStyle(color: m.kind == 'gap' ? Colors.red : Colors.grey, fontSize: 12)),
            ),
          ),
          if (m.kind == 'gap') warn,
          if (m.kind == 'gap') TextButton(onPressed: () => insertAfter(i), child: const Text('＋ 在这里补消息')),
        ]),
      );
    }
    final me = m.s == 'me';
    final who = GestureDetector(
      onTap: () {
        setState(() => m.s = me ? 'other' : 'me');
        saveRecord();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(color: me ? cs.primaryContainer : Colors.grey.shade300, borderRadius: BorderRadius.circular(6)),
        child: Text('${no != null ? '#$no ' : ''}${nm(m.s)}', style: const TextStyle(fontSize: 12)),
      ),
    );
    final bub = Flexible(
      child: Column(
        crossAxisAlignment: me ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          GestureDetector(
            onTap: () => edit(i),
            onLongPress: () => insertAfter(i),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 6),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: m.flag ? Colors.amber.shade100 : (me ? cs.primaryContainer.withOpacity(0.6) : Colors.white),
                border: Border.all(color: m.flag ? Colors.orange : Colors.grey.shade300, width: m.flag ? 2 : 1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (m.kind == 'img' && m.img != null && File(m.img!).existsSync())
                  Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.file(File(m.img!), width: 150)),
                    if (m.caption != null) Text('图中文字：${m.caption}', style: const TextStyle(fontSize: 11, color: Colors.grey)),
                  ])
                else
                  Text(m.t, style: const TextStyle(fontSize: 15)),
                if (m.quote != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text('↳ 引用：${m.quote}', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
              ]),
            ),
          ),
          if (showOrig && m.kind == 'text' && m.crop != null && File(m.crop!).existsSync())
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Opacity(opacity: 0.9, child: Image.file(File(m.crop!), width: 220)),
            ),
          warn,
        ],
      ),
    );
    final del = IconButton(
        icon: const Icon(Icons.close, size: 16, color: Colors.redAccent),
        onPressed: () {
          setState(() => msgs.removeAt(i));
          saveRecord();
        });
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
