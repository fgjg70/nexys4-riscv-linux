#!/usr/bin/env python3
"""
tools/gen_zh_assets.py — Generate crisp 8x16 ASCII + 16x16 Chinese bitmap fonts
and frequency-ranked Pinyin (single-char + multi-char phrase) C headers for
Nexys 4 DDR 800x600 SVGA UTF-8 Linux terminal (sw/linux/nx4_term/).

Requirements:
  - Pillow (PIL) + Windows SimSun (simsun.ttc, embedded 16x16 bitmap strikes)
  - pypinyin + jieba (can be installed into a scratch dir via --pypkgs)
"""
from __future__ import annotations

import argparse
import os
import sys
from collections import defaultdict
from pathlib import Path


CURATED_PHRASES = [
    # Daily & conversation
    ("nihao", "你好"), ("ninhao", "您好"), ("xiexie", "谢谢"), ("zaijian", "再见"),
    ("qingwen", "请问"), ("bangwo", "帮我"), ("keyi", "可以"), ("meiyou", "没有"),
    ("shenme", "什么"), ("zenme", "怎么"), ("zenmeyang", "怎么样"), ("weishenme", "为什么"),
    ("shishenme", "是什么"), ("younaxie", "有哪些"), ("xianzai", "现在"), ("yijing", "已经"),
    ("yinwei", "因为"), ("suoyi", "所以"), ("danshi", "但是"), ("ruguo", "如果"),
    ("wenti", "问题"), ("bangzhu", "帮助"), ("jieshi", "解释"), ("jieshiyixia", "解释一下"),
    ("xieyige", "写一个"), ("meiwenti", "没问题"), ("feichang", "非常"), ("henhao", "很好"),
    ("bucuo", "不错"), ("jintian", "今天"), ("mingtian", "明天"), ("shijian", "时间"),
    ("shijie", "世界"), ("zhongguo", "中国"), ("zhongwen", "中文"), ("yingwen", "英文"),
    ("pinyin", "拼音"), ("shurufa", "输入法"), ("hanzi", "汉字"), ("ziku", "字库"),
    ("laoshi", "老师"), ("tongxue", "同学"), ("pengyou", "朋友"), ("gongzuo", "工作"),
    ("xuexi", "学习"), ("shenghuo", "生活"), ("diannao", "电脑"), ("shouji", "手机"),
    ("tianqi", "天气"), ("wangluo", "网络"), ("lianwang", "联网"), ("wuxian", "无线"),
    # Embedded / FPGA / RISC-V / Linux / AI Agent domain
    ("kaifaban", "开发板"), ("chuliqi", "处理器"), ("caozuoxitong", "操作系统"),
    ("rengongzhineng", "人工智能"), ("damoxing", "大模型"), ("shenduxuexi", "深度学习"),
    ("duomotai", "多模态"), ("fenbianlv", "分辨率"), ("xianshiping", "显示屏"),
    ("xianshi", "显示"), ("pingmu", "屏幕"), ("zhongduan", "终端"), ("minglinghang", "命令行"),
    ("bianyiqi", "编译器"), ("bianyi", "编译"), ("neicun", "内存"), ("yingpan", "硬盘"),
    ("shizhong", "时钟"), ("pinlv", "频率"), ("zhupin", "主频"), ("dianliang", "点亮"),
    ("ximie", "熄灭"), ("liushuideng", "流水灯"), ("shumaguan", "数码管"),
    ("bomakaiguan", "拨码开关"), ("kaiguan", "开关"), ("anjian", "按键"), ("jianpan", "键盘"),
    ("shexiangtou", "摄像头"), ("paizhao", "拍照"), ("shibie", "识别"), ("tuxiang", "图像"),
    ("daima", "代码"), ("chengxu", "程序"), ("hanshu", "函数"), ("wenjian", "文件"),
    ("mulu", "目录"), ("yunxing", "运行"), ("chakan", "查看"), ("zhuangtai", "状态"),
    ("xitong", "系统"), ("wendu", "温度"), ("sudu", "速度"), ("xingneng", "性能"),
    ("tuxing", "图形"), ("jiemian", "界面"), ("youxi", "游戏"), ("yanse", "颜色"),
    ("hongse", "红色"), ("lvse", "绿色"), ("lanse", "蓝色"), ("baise", "白色"),
    ("huangse", "黄色"), ("heise", "黑色"), ("shuzi", "数字"), ("zifu", "字符"),
    ("chuankou", "串口"), ("yitaiwang", "以太网"), ("lanya", "蓝牙"), ("daili", "代理"),
    ("qudong", "驱动"), ("neihe", "内核"), ("shebeishu", "设备树"), ("jingxiang", "镜像"),
    ("shaolu", "烧录"), ("yanzheng", "验证"), ("ceshi", "测试"), ("chenggong", "成功"),
    ("shibai", "失败"), ("qidong", "启动"), ("chongqi", "重启"), ("guanbi", "关闭"),
    ("dakai", "打开"), ("quanbu", "全部"), ("suoyou", "所有"), ("dabian", "答辩"),
    ("zhanshi", "展示"), ("yanshi", "演示"), ("xiangmu", "项目"), ("yuanli", "原理"),
    ("jiagou", "架构"), ("sheji", "设计"), ("youhua", "优化"), ("xiaoguo", "效果"),
    ("yingjian", "硬件"), ("ruanjian", "软件"), ("jiekou", "接口"), ("zongxian", "总线"),
    ("huancun", "缓存"), ("zhongduan", "中断"), ("jicunqi", "寄存器"), ("boxing", "波形"),
    ("fangzhen", "仿真"), ("shixu", "时序"), ("zonghe", "综合"), ("buju", "布局"),
    ("buxian", "布线"), ("biteliu", "比特流"), ("deng", "灯"), ("xiaoguo", "效果"),
    ("shuru", "输入"), ("shuchu", "输出"), ("jiaohu", "交互"), ("zhichi", "支持"),
    ("fuzai", "负载"), ("jincheng", "进程"), ("jiaoben", "脚本"), ("fuwuqi", "服务器"),
]

# Ensure ultra-high-frequency single characters always rank #1 for key syllables
TOP1_OVERRIDES = {
    "a": "啊阿",
    "ai": "爱哀",
    "an": "安按案暗",
    "ba": "把八吧巴拔",
    "bai": "白百败摆",
    "ban": "板半办版班般",
    "bang": "帮棒榜",
    "bao": "报保包宝爆",
    "bei": "被北备倍背杯",
    "ben": "本奔苯",
    "bi": "比必笔闭币避",
    "bian": "变边编便遍辨",
    "biao": "表标",
    "bie": "别",
    "bing": "并病兵冰",
    "bo": "波拨播博伯",
    "bu": "不部步布补",
    "cai": "才采菜财猜",
    "can": "参残餐",
    "ce": "测策册侧",
    "cha": "查差插茶",
    "chan": "产",
    "chang": "长常场厂唱",
    "chao": "超朝潮",
    "che": "车彻撤",
    "chen": "陈沉晨尘",
    "cheng": "成程城称承乘",
    "chi": "持吃迟池尺",
    "chong": "重充冲虫",
    "chu": "出处初除触储",
    "chuan": "传串穿船",
    "chuang": "创窗床",
    "ci": "次此词磁辞",
    "cong": "从",
    "cuo": "错措",
    "da": "大打达答搭",
    "dai": "代带待袋戴",
    "dan": "但单弹担淡",
    "dang": "当党档挡",
    "dao": "到道导倒岛刀",
    "de": "的得德",
    "deng": "等灯登",
    "di": "地第低底帝递",
    "dian": "点电典店垫",
    "diao": "调掉吊",
    "ding": "定顶订丁",
    "dong": "动东懂冬冻",
    "dou": "都斗豆",
    "du": "度读独都毒督",
    "duan": "端段短断",
    "dui": "对队堆",
    "duo": "多度夺朵",
    "e": "额恶俄",
    "er": "而二儿尔耳",
    "fa": "发法罚乏",
    "fan": "反范返翻繁饭",
    "fang": "方放防访房仿",
    "fei": "非费飞废肥",
    "fen": "分份粉纷",
    "feng": "风封丰峰",
    "fu": "服复副负附符幅复",
    "gai": "改该概盖",
    "gan": "感干敢赶",
    "gang": "刚钢港",
    "gao": "高告搞稿",
    "ge": "个各格格歌割",
    "gei": "给",
    "gen": "根跟",
    "geng": "更",
    "gong": "工公共功供攻",
    "gou": "构够购沟",
    "gu": "固古故估股谷",
    "gua": "挂",
    "guan": "关管观官馆惯",
    "guang": "光广",
    "gui": "规归贵轨硅",
    "guo": "国过果",
    "hai": "还海害孩",
    "han": "汉含函寒焊",
    "hang": "行航",
    "hao": "好号毫耗",
    "he": "和合何核河盒",
    "hei": "黑",
    "hen": "很狠恨",
    "heng": "横恒衡",
    "hong": "红宏洪",
    "hou": "后候厚",
    "hu": "互户护呼忽湖",
    "hua": "化话画花划华滑",
    "huai": "坏怀",
    "huan": "换环缓还欢",
    "huang": "黄皇慌",
    "hui": "会回汇灰绘毁",
    "hun": "混婚",
    "huo": "或活火获货",
    "ji": "机及基极记计级集技即激既",
    "jia": "家加价架假甲",
    "jian": "见间建件检键减简尖兼",
    "jiang": "将讲降江奖",
    "jiao": "交教较角脚叫校",
    "jie": "接解结界节阶截借",
    "jin": "进今近金紧仅尽禁",
    "jing": "经精京境静警镜晶",
    "jiu": "就九久旧救究",
    "ju": "据具局举句距聚",
    "jue": "决觉绝",
    "jun": "军均君",
    "kai": "开凯",
    "kan": "看刊砍",
    "kang": "抗康",
    "kao": "考靠烤",
    "ke": "可科克客刻课颗壳",
    "kong": "空控孔恐",
    "kou": "口扣",
    "ku": "库苦酷哭",
    "kuai": "快块",
    "kuan": "宽款",
    "kuang": "框况矿狂",
    "kui": "馈亏",
    "kun": "困昆",
    "kuo": "扩括阔",
    "la": "拉啦辣",
    "lai": "来赖",
    "lan": "蓝栏览拦",
    "lang": "浪朗",
    "lao": "老劳牢",
    "le": "了乐勒",
    "lei": "类累雷",
    "leng": "冷",
    "li": "理力立利里离历例励",
    "lian": "连联练脸链",
    "liang": "两量亮良凉",
    "liao": "料聊了疗",
    "lie": "列裂烈",
    "lin": "林临邻零",
    "ling": "令领零另灵铃",
    "liu": "流留六刘",
    "long": "龙隆笼",
    "lou": "楼漏露",
    "lu": "路录陆露炉",
    "luan": "乱",
    "lun": "论轮",
    "luo": "落罗逻裸",
    "lv": "绿率旅律滤",
    "ma": "码吗马妈麻",
    "mai": "买脉卖麦",
    "man": "满慢漫曼",
    "mang": "忙盲",
    "mao": "毛冒贸猫",
    "me": "么",
    "mei": "没美每媒枚妹",
    "men": "们门",
    "meng": "梦猛盟",
    "mi": "密米迷秘",
    "mian": "面免棉眠",
    "miao": "秒描妙庙",
    "mie": "灭",
    "min": "民敏",
    "ming": "明名命鸣",
    "mo": "模末莫默磨膜魔",
    "mou": "某谋",
    "mu": "目木母幕",
    "na": "那拿哪纳",
    "nai": "耐乃奶",
    "nan": "南难男",
    "nao": "脑闹",
    "ne": "呢",
    "nei": "内",
    "neng": "能",
    "ni": "你拟逆尼泥",
    "nian": "年念粘",
    "niao": "鸟",
    "nin": "您",
    "ning": "宁凝",
    "niu": "牛扭纽",
    "nong": "农浓弄",
    "nu": "努怒",
    "nuan": "暖",
    "nv": "女",
    "ou": "偶欧",
    "pa": "怕爬拍",
    "pai": "拍排派牌",
    "pan": "盘判盼攀",
    "pang": "旁胖",
    "pao": "跑炮泡抛",
    "pei": "配培赔陪",
    "pen": "喷盆",
    "peng": "朋碰棚",
    "pi": "批皮匹疲",
    "pian": "片偏篇骗",
    "piao": "票漂",
    "pin": "品频拼贫",
    "ping": "平屏评凭瓶",
    "po": "破迫坡颇",
    "pu": "普铺谱扑",
    "qi": "起其期气器七企启奇齐",
    "qian": "前千浅签潜欠钱",
    "qiang": "强墙抢枪",
    "qiao": "桥巧敲",
    "qie": "且切",
    "qin": "亲侵勤",
    "qing": "清情请轻青晴",
    "qiong": "穷",
    "qiu": "求球秋",
    "qu": "去区取曲趣驱趋",
    "quan": "全权圈泉劝",
    "que": "确却缺",
    "qun": "群",
    "ran": "然燃染",
    "rang": "让",
    "rao": "绕扰",
    "re": "热惹",
    "ren": "人认任忍仁",
    "reng": "仍扔",
    "ri": "日",
    "rong": "容融荣",
    "rou": "肉柔",
    "ru": "如入乳",
    "ruan": "软",
    "rui": "锐瑞",
    "run": "润",
    "ruo": "若弱",
    "sa": "撒萨",
    "sai": "赛塞",
    "san": "三散伞",
    "sang": "丧桑",
    "sao": "扫",
    "se": "色塞",
    "sen": "森",
    "sha": "杀沙啥",
    "shai": "筛晒",
    "shan": "山删闪善扇",
    "shang": "上商伤尚赏",
    "shao": "少烧稍哨",
    "she": "设社涉射摄舍舌",
    "shen": "什深身神审伸申甚",
    "sheng": "生声省胜升盛剩",
    "shi": "是时事十实使世市师式识试示视室始释",
    "shou": "手收受首守售授瘦",
    "shu": "数书输术属熟树鼠束",
    "shua": "刷",
    "shuai": "率衰摔帅",
    "shuan": "栓",
    "shuang": "双爽",
    "shui": "水谁睡税",
    "shun": "顺瞬",
    "shuo": "说硕",
    "si": "思四司死似私丝",
    "song": "送松宋",
    "sou": "搜",
    "su": "速素苏诉宿塑",
    "suan": "算酸",
    "sui": "随岁虽碎",
    "sun": "损孙",
    "suo": "所缩锁索",
    "ta": "他它她塔踏",
    "tai": "台态太抬泰",
    "tan": "谈探弹碳坦",
    "tang": "堂唐糖躺",
    "tao": "套讨逃陶",
    "te": "特",
    "teng": "腾疼",
    "ti": "提体题替梯踢",
    "tian": "天添田填甜",
    "tiao": "条调跳挑",
    "tie": "贴铁",
    "ting": "听停厅庭挺",
    "tong": "同通统痛铜筒",
    "tou": "头投透偷",
    "tu": "图突土途涂吐",
    "tuan": "团",
    "tui": "推退腿",
    "tun": "吞",
    "tuo": "托脱拓妥",
    "wa": "挖瓦哇",
    "wai": "外歪",
    "wan": "完万晚玩弯碗",
    "wang": "网往望王忘旺",
    "wei": "为位维微未威伟委卫尾围",
    "wen": "文问温闻稳纹",
    "wo": "我握卧窝",
    "wu": "无物五务误武午舞屋",
    "xi": "系西习细息洗吸稀喜席",
    "xia": "下夏狭吓",
    "xian": "现先线限显险鲜闲",
    "xiang": "相想向象像项响详香箱",
    "xiao": "小效消校笑销晓",
    "xie": "写些协谢斜鞋",
    "xin": "新心信芯辛欣",
    "xing": "行性形星兴型醒",
    "xiong": "雄兄胸熊",
    "xiu": "修休秀袖",
    "xu": "需许续序虚须徐",
    "xuan": "选宣旋悬",
    "xue": "学雪血削",
    "xun": "训迅寻循讯",
    "ya": "压亚雅牙押呀",
    "yan": "研严演言验眼颜沿延烟",
    "yang": "样阳养央扬氧",
    "yao": "要药遥摇邀咬",
    "ye": "也业夜页野爷液",
    "yi": "一以已意议义易移依仪亿艺异益译",
    "yin": "因音引印银阴隐",
    "ying": "应影硬英营映迎赢",
    "yong": "用永拥勇",
    "you": "有由又优油游右友幼",
    "yu": "于与语预余域遇育雨鱼",
    "yuan": "原元源远院员圆愿",
    "yue": "月越约阅乐跃",
    "yun": "运云允匀",
    "za": "杂砸",
    "zai": "在再载灾",
    "zan": "赞暂咱",
    "zang": "藏脏",
    "zao": "造早遭噪燥",
    "ze": "则责择泽",
    "zen": "怎",
    "zeng": "增曾赠",
    "zha": "扎炸渣",
    "zhai": "窄摘债",
    "zhan": "展战占站粘暂",
    "zhang": "张长章掌涨帐障",
    "zhao": "找照招召着赵",
    "zhe": "这者着折哲遮",
    "zhen": "真针阵振震镇珍",
    "zheng": "正政整证争征挣",
    "zhi": "之只知制直指至治质值志支职纸置智",
    "zhong": "中重种终钟忠众",
    "zhou": "周州轴洲昼",
    "zhu": "主住注助著筑逐柱",
    "zhua": "抓",
    "zhuan": "转专传赚砖",
    "zhuang": "装状撞庄",
    "zhui": "追",
    "zhun": "准",
    "zhuo": "桌着捉",
    "zi": "自资字子紫仔",
    "zong": "总宗综纵棕",
    "zou": "走奏",
    "zu": "组足族阻租祖",
    "zuan": "钻",
    "zui": "最嘴罪醉",
    "zun": "尊遵",
    "zuo": "作做左坐座昨",
}


def collect_gb2312_chars() -> tuple[set[int], set[int]]:
    """Return (level1_codepoints, all_gb2312_hanzi_codepoints)."""
    l1 = set()
    all_hanzi = set()
    # GB2312 Hanzi regions:
    #   Level 1: 0xB0..0xD7, 0xA1..0xFE (3,755 chars)
    #   Level 2: 0xD8..0xF7, 0xA1..0xFE (3,008 chars)
    for b1 in range(0xB0, 0xF8):
        for b2 in range(0xA1, 0xFF):
            try:
                ch = bytes([b1, b2]).decode("gb2312")
            except UnicodeDecodeError:
                continue
            if len(ch) == 1:
                cp = ord(ch)
                all_hanzi.add(cp)
                if b1 <= 0xD7:
                    l1.add(cp)
    return l1, all_hanzi


def collect_extra_symbols() -> set[int]:
    """Essential CJK full-width punctuation, symbols, and full-width ASCII."""
    extra_str = (
        "\u3000"  # full-width space
        "，。！？、；：“”‘’（）【】《》〈〉「」『』〔〕"
        "—…·～￥％＃＠＆＊＋－＝／＼｜＿"
        "℃°×÷±≈≠≤≥∞√∑∏∫"
        "→←↑↓↔↕⇒⇐"
        "★☆●○◆◇■□▲△▼▽✓✗"
        "０１２３４５６７８９"
        "ＡＢＣＤＥＦＧＨＩＪＫＬＭＮＯＰＱＲＳＴＵＶＷＸＹＺ"
        "ａｂｃｄｅｆｇｈｉｊｋｌｍｎｏｐｑｒｓｔｕｖｗｘｙｚ"
    )
    # Also ensure every character used in CURATED_PHRASES / TOP1_OVERRIDES is present
    for _, word in CURATED_PHRASES:
        extra_str += word
    for chars in TOP1_OVERRIDES.values():
        extra_str += chars
    return {ord(c) for c in extra_str if ord(c) >= 0x80 and ord(c) <= 0xFFFF}


def render_ascii_8x16(font) -> list[list[int]]:
    from PIL import Image, ImageDraw
    glyphs = []
    for code in range(0x20, 0x7F):
        img = Image.new("1", (8, 16), 0)
        draw = ImageDraw.Draw(img)
        draw.fontmode = "1"
        draw.text((0, 0), chr(code), fill=1, font=font)
        rows = []
        for y in range(16):
            b = 0
            for x in range(8):
                if img.getpixel((x, y)):
                    b |= (0x80 >> x)
            rows.append(b)
        glyphs.append(rows)
    return glyphs


def render_zh_16x16(font, codepoints: list[int]) -> list[list[int]]:
    from PIL import Image, ImageDraw
    glyphs = []
    for cp in codepoints:
        img = Image.new("1", (16, 16), 0)
        draw = ImageDraw.Draw(img)
        draw.fontmode = "1"
        draw.text((0, 0), chr(cp), fill=1, font=font)
        data = []
        for y in range(16):
            hi = 0
            lo = 0
            for x in range(8):
                if img.getpixel((x, y)):
                    hi |= (0x80 >> x)
            for x in range(8):
                if img.getpixel((x + 8, y)):
                    lo |= (0x80 >> x)
            data.append(hi)
            data.append(lo)
        glyphs.append(data)
    return glyphs


def load_jieba_freq() -> tuple[dict[str, int], list[tuple[str, int]]]:
    import jieba
    dict_path = Path(jieba.__file__).resolve().parent / "dict.txt"
    char_freq: dict[str, int] = defaultdict(int)
    word_freqs: list[tuple[str, int]] = []
    with dict_path.open("r", encoding="utf-8") as f:
        for line in f:
            parts = line.strip().split()
            if len(parts) < 2:
                continue
            word = parts[0]
            try:
                freq = int(parts[1])
            except ValueError:
                continue
            if len(word) == 1:
                char_freq[word] += freq * 3
            else:
                word_freqs.append((word, freq))
                for c in word:
                    char_freq[c] += max(1, freq // 10)
    return char_freq, word_freqs


def normalize_py(s: str) -> str:
    s = s.lower().replace("ü", "v").replace("u:", "v")
    return "".join(c for c in s if "a" <= c <= "z")


def build_pinyin_tables(
    l1_cps: set[int],
    all_hanzi_cps: set[int],
    all_font_cps: set[int],
    max_phrases: int,
) -> tuple[list[tuple[str, list[int]]], list[tuple[str, list[int]]]]:
    import pypinyin
    from pypinyin import Style

    char_freq, word_freqs = load_jieba_freq()

    # 1. Single-character map: syllable -> dict[cp -> is_primary]
    syl_map: dict[str, dict[int, bool]] = defaultdict(dict)
    for cp in sorted(all_hanzi_cps):
        ch = chr(cp)
        primary_list = pypinyin.lazy_pinyin(ch, style=Style.NORMAL, errors="ignore")
        primary_py = normalize_py(primary_list[0]) if primary_list else ""
        readings = pypinyin.pinyin(ch, style=Style.NORMAL, heteronym=True, errors="ignore")
        if not readings or not readings[0]:
            continue
        for raw in readings[0]:
            py = normalize_py(raw)
            if py and len(py) <= 6:
                is_prim = (py == primary_py)
                syl_map[py][cp] = syl_map[py].get(cp, False) or is_prim

    # Ensure TOP1_OVERRIDES characters are registered as primary in their syllable
    for py, chars in TOP1_OVERRIDES.items():
        for ch in chars:
            cp = ord(ch)
            if cp in all_font_cps:
                syl_map[py][cp] = True

    syl_entries: list[tuple[str, list[int]]] = []
    for py in sorted(syl_map.keys()):
        override_str = TOP1_OVERRIDES.get(py, "")
        override_rank = {ord(ch): idx for idx, ch in enumerate(override_str)}

        def sort_key(cp: int) -> tuple[int, int, int, int, int]:
            if cp in override_rank:
                return (0, override_rank[cp], 0, 0, cp)
            is_prim = 0 if syl_map[py][cp] else 1
            is_l1 = 0 if cp in l1_cps else 1
            freq = char_freq.get(chr(cp), 0)
            return (1, is_prim, is_l1, -freq, cp)

        ranked = sorted(syl_map[py].keys(), key=sort_key)
        syl_entries.append((py, ranked))

    # 2. Multi-character phrase map: pinyin_joined -> ranked list of unique words
    phrase_scores: dict[tuple[str, str], int] = {}

    # Seed curated domain phrases with very high priority
    for idx, (py_raw, word) in enumerate(CURATED_PHRASES):
        if len(word) < 2 or len(word) > 6:
            continue
        if not all(ord(c) in all_font_cps for c in word):
            continue
        py = normalize_py(py_raw)
        if 2 <= len(py) <= 18:
            phrase_scores[(py, word)] = 10_000_000 - idx * 100

    # Add top frequency 2..3-char words from jieba dict
    word_freqs.sort(key=lambda x: -x[1])
    added = 0
    for word, freq in word_freqs:
        if added >= max_phrases:
            break
        if len(word) < 2 or len(word) > 3:
            continue
        if not all(ord(c) in l1_cps for c in word):
            continue
        py_list = pypinyin.lazy_pinyin(word, style=Style.NORMAL, errors="ignore")
        if len(py_list) != len(word):
            continue
        py = "".join(normalize_py(p) for p in py_list)
        if not (2 <= len(py) <= 14):
            continue
        key = (py, word)
        if key not in phrase_scores:
            phrase_scores[key] = freq
            added += 1

    # Group by pinyin, keep top 6 phrases per pinyin string, sort globally by pinyin
    by_py: dict[str, list[tuple[str, int]]] = defaultdict(list)
    for (py, word), sc in phrase_scores.items():
        by_py[py].append((word, sc))

    phrase_entries: list[tuple[str, list[int]]] = []
    for py in sorted(by_py.keys()):
        words_sorted = sorted(by_py[py], key=lambda x: (-x[1], x[0]))[:6]
        for word, _ in words_sorted:
            phrase_entries.append((py, [ord(c) for c in word]))

    return syl_entries, phrase_entries


def write_ascii_header(path: Path, glyphs: list[list[int]]) -> None:
    lines = [
        "/* Auto-generated by tools/gen_zh_assets.py — 8x16 crisp ASCII bitmap font (SimSun strike) */",
        "#ifndef NX4_ASCII_FONT8X16_H",
        "#define NX4_ASCII_FONT8X16_H",
        "",
        "static const unsigned char ascii_font8x16[95][16] = {",
    ]
    for i, rows in enumerate(glyphs):
        ch = chr(0x20 + i)
        label = ch if ch not in ("\\", "'", "*") else f"0x{0x20 + i:02X}"
        hex_str = ", ".join(f"0x{b:02X}" for b in rows)
        lines.append(f"    {{ {hex_str} }}, /* {label} */")
    lines += [
        "};",
        "",
        "#endif /* NX4_ASCII_FONT8X16_H */",
        "",
    ]
    path.write_text("\n".join(lines), encoding="utf-8")


def write_zh_font_header(path: Path, codepoints: list[int], glyphs: list[list[int]]) -> None:
    lines = [
        "/* Auto-generated by tools/gen_zh_assets.py — 16x16 GB2312 + CJK punctuation bitmap font */",
        "#ifndef NX4_ZH_FONT16_H",
        "#define NX4_ZH_FONT16_H",
        "",
        f"#define ZH_FONT_COUNT {len(codepoints)}",
        "",
        "static const unsigned short zh_font_cp[ZH_FONT_COUNT] = {",
    ]
    for i in range(0, len(codepoints), 12):
        chunk = ", ".join(f"0x{cp:04X}" for cp in codepoints[i : i + 12])
        lines.append(f"    {chunk},")
    lines += [
        "};",
        "",
        "static const unsigned char zh_font_bmp[ZH_FONT_COUNT][32] = {",
    ]
    for data in glyphs:
        chunk = ",".join(f"0x{b:02X}" for b in data)
        lines.append(f"{{{chunk}}},")
    lines += [
        "};",
        "",
        "#endif /* NX4_ZH_FONT16_H */",
        "",
    ]
    path.write_text("\n".join(lines), encoding="utf-8")


def write_pinyin_header(
    path: Path,
    syl_entries: list[tuple[str, list[int]]],
    phrase_entries: list[tuple[str, list[int]]],
) -> None:
    char_pool: list[int] = []
    syl_meta: list[tuple[str, int, int]] = []
    for py, cps in syl_entries:
        syl_meta.append((py, len(char_pool), len(cps)))
        char_pool.extend(cps)

    phrase_pool: list[int] = []
    phrase_meta: list[tuple[str, int, int]] = []
    for py, cps in phrase_entries:
        phrase_meta.append((py, len(phrase_pool), len(cps)))
        phrase_pool.extend(cps)

    lines = [
        "/* Auto-generated by tools/gen_zh_assets.py — Frequency-ranked Pinyin IME dictionary */",
        "#ifndef NX4_ZH_PINYIN_H",
        "#define NX4_ZH_PINYIN_H",
        "",
        f"#define PY_SYL_COUNT    {len(syl_meta)}",
        f"#define PY_CHAR_POOL_N  {len(char_pool)}",
        f"#define PY_PHRASE_COUNT {len(phrase_meta)}",
        f"#define PY_PHRASE_POOL_N {len(phrase_pool)}",
        "",
        "typedef struct { const char *py; unsigned short off; unsigned short cnt; } py_syl_t;",
        "typedef struct { const char *py; unsigned short off; unsigned char len; } py_phrase_t;",
        "",
        "static const unsigned short py_char_pool[PY_CHAR_POOL_N] = {",
    ]
    for i in range(0, len(char_pool), 12):
        chunk = ",".join(f"0x{cp:04X}" for cp in char_pool[i : i + 12])
        lines.append(f"    {chunk},")
    lines += [
        "};",
        "",
        "static const py_syl_t py_syl_table[PY_SYL_COUNT] = {",
    ]
    for py, off, cnt in syl_meta:
        lines.append(f'    {{"{py}", {off}, {cnt}}},')
    lines += [
        "};",
        "",
        "static const unsigned short py_phrase_pool[PY_PHRASE_POOL_N] = {",
    ]
    for i in range(0, len(phrase_pool), 12):
        chunk = ",".join(f"0x{cp:04X}" for cp in phrase_pool[i : i + 12])
        lines.append(f"    {chunk},")
    lines += [
        "};",
        "",
        "static const py_phrase_t py_phrase_table[PY_PHRASE_COUNT] = {",
    ]
    for py, off, length in phrase_meta:
        lines.append(f'    {{"{py}", {off}, {length}}},')
    lines += [
        "};",
        "",
        "#endif /* NX4_ZH_PINYIN_H */",
        "",
    ]
    path.write_text("\n".join(lines), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out-dir", type=Path, default=Path("sw/linux/nx4_term"))
    parser.add_argument("--font", type=Path, default=Path(r"C:\Windows\Fonts\simsun.ttc"))
    parser.add_argument("--pypkgs", type=Path, default=None, help="Extra sys.path for pypinyin/jieba")
    parser.add_argument("--max-phrases", type=int, default=1800)
    args = parser.parse_args()

    if args.pypkgs and args.pypkgs.exists():
        sys.path.insert(0, str(args.pypkgs))

    from PIL import ImageFont

    if not args.font.is_file():
        raise FileNotFoundError(f"Font not found: {args.font}")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    font = ImageFont.truetype(str(args.font), 16)

    l1_cps, all_hanzi_cps = collect_gb2312_chars()
    extra_cps = collect_extra_symbols()
    all_font_cps = sorted(all_hanzi_cps | extra_cps)

    print(f"GB2312 L1={len(l1_cps)}, All Hanzi={len(all_hanzi_cps)}, Extra={len(extra_cps)}, Total 16x16 glyphs={len(all_font_cps)}")

    ascii_glyphs = render_ascii_8x16(font)
    zh_glyphs = render_zh_16x16(font, all_font_cps)
    syl_entries, phrase_entries = build_pinyin_tables(
        l1_cps, all_hanzi_cps, set(all_font_cps), args.max_phrases
    )

    write_ascii_header(args.out_dir / "ascii_font8x16.h", ascii_glyphs)
    write_zh_font_header(args.out_dir / "zh_font16.h", all_font_cps, zh_glyphs)
    write_pinyin_header(args.out_dir / "zh_pinyin.h", syl_entries, phrase_entries)

    # Sanity checks on key syllables and phrases
    syl_dict = {py: "".join(chr(c) for c in cps[:8]) for py, cps in syl_entries}
    for test_py in ("wo", "ni", "shi", "de", "zhong", "wen", "lv", "pin", "yin", "deng"):
        print(f"  syl[{test_py:5s}] -> {syl_dict.get(test_py, '')}")
    phr_dict: dict[str, list[str]] = defaultdict(list)
    for py, cps in phrase_entries:
        phr_dict[py].append("".join(chr(c) for c in cps))
    for test_ph in ("nihao", "zhongwen", "kaifaban", "shumaguan", "dianliang", "fenbianlv"):
        print(f"  phr[{test_ph:10s}] -> {phr_dict.get(test_ph, [])}")

    font_bytes = len(all_font_cps) * 34 + 95 * 16
    py_bytes = sum(len(c) for _, c in syl_entries) * 2 + len(syl_entries) * 8 + sum(len(c) for _, c in phrase_entries) * 2 + len(phrase_entries) * 8
    print(f"Estimated binary data footprint: font={font_bytes/1024:.1f} KiB, pinyin={py_bytes/1024:.1f} KiB, total={(font_bytes+py_bytes)/1024:.1f} KiB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
