// ZepLaoMod - ObjC runtime enumerator for Zalo iOS
// Dumps classes + methods to <ZALO_DATA_UUID>/tmp/zx_dump.jsonl on device
// Zalo data container UUID found via: grep -rl zingalo /var/mobile/Containers/Data/Application/*/Library/Preferences/
'use strict';

function ex(name) {
    var f = null;
    try { if (Module.getGlobalExportByName) f = Module.getGlobalExportByName(name); } catch (e) {}
    if (!f) { try { f = Module.findExportByName(null, name); } catch (e) {} }
    if (!f) { try { f = Module.findExportByName('libobjc.A.dylib', name); } catch (e) {} }
    if (!f) throw new Error('missing export ' + name);
    return f;
}

var objc_getClassList   = new NativeFunction(ex('objc_getClassList'), 'int', ['pointer', 'int']);
var class_getName       = new NativeFunction(ex('class_getName'), 'pointer', ['pointer']);
var class_copyMethodList= new NativeFunction(ex('class_copyMethodList'), 'pointer', ['pointer', 'pointer']);
var object_getClass     = new NativeFunction(ex('object_getClass'), 'pointer', ['pointer']);
var method_getName      = new NativeFunction(ex('method_getName'), 'pointer', ['pointer']);
var method_getTypeEncoding = new NativeFunction(ex('method_getTypeEncoding'), 'pointer', ['pointer']);
var sel_getName         = new NativeFunction(ex('sel_getName'), 'pointer', ['pointer']);
var free                = new NativeFunction(ex('free'), 'void', ['pointer']);

function cstr(p) { try { return p.isNull() ? null : p.readCString(); } catch (e) { return null; } }

// ---- target classes from ZXHookEngine rules ----
var RULE_CLASSES = [
    'ChatDataManager','ChatOperationProcessor','ChatSendSeenDataManager',
    'ChatSocketCmdHelper','ChatUIManager','CommFeatureBase.ZCFQualityPickerConfig',
    'FIRAnalytics','FeatureManager','FilePickerObject','UXMediaPickerUnities',
    'UXSessionContext','ZAChatVideoExporter','ZAVideoExportHelper',
    'ZAVideoExportManager','ZCFPickerConfig','ZCloudFoundation.ZCloudFileSetting',
    'ZaloTableViewController'
];

// name regex: dump ALL methods of matching classes
var NAME_RE = /chat|message|msg|seen|typing|ttl|recall|undo|socket|send|conv|zalo|zcf|uxmedia|uxsession|filepicker|vide|quality|cloud|feature|firebase|fir|native|ad|track|log|e2ee|encrypt|expire|delete|bubble|cell|table/i;

// phase-B: for classes NOT matching NAME_RE, record methods matching this
var METHOD_KW_RE = /seen|typing|ttl|recall|undo|e2ee|selfdelete|self_delete|expire|doh|firebase|qos/i;

var out = new File('/var/mobile/Containers/Data/Application/<ZALO_DATA_UUID>/tmp/zx_dump.jsonl', 'w');
function emit(obj) { out.write(JSON.stringify(obj) + '\n'); }

function methodsOf(clsPtr, isMeta) {
    var cnt = Memory.alloc(8);
    var list = class_copyMethodList(isMeta ? object_getClass(clsPtr) : clsPtr, cnt);
    var n = cnt.readU32();
    var res = [];
    if (!list.isNull()) {
        for (var i = 0; i < n; i++) {
            var m = list.add(i * Process.pointerSize).readPointer();
            var sel = method_getName(m);
            var name = cstr(sel_getName(sel));
            var type = cstr(method_getTypeEncoding(m));
            if (name) res.push(type ? name + '|' + type : name);
        }
        free(list);
    }
    return res;
}

// ---- enumerate all classes ----
var count = objc_getClassList(ptr(0), 0);
var buf = Memory.alloc(count * Process.pointerSize);
count = objc_getClassList(buf, count);
send({t:'info', msg:'total classes: ' + count});

var nameMatched = 0, kwHits = 0;
for (var i = 0; i < count; i++) {
    var cls = buf.add(i * Process.pointerSize).readPointer();
    var cname = cstr(class_getName(cls));
    if (!cname) continue;

    var isRule = RULE_CLASSES.indexOf(cname) >= 0;
    var nameMatch = NAME_RE.test(cname);

    if (isRule || nameMatch) {
        nameMatched++;
        emit({t:'cls', name: cname, rule: isRule,
              inst: methodsOf(cls, false), clsM: methodsOf(cls, true)});
    } else {
        var hitsI = [], hitsC = [];
        var cnt = Memory.alloc(8);
        var list = class_copyMethodList(cls, cnt);
        var n = cnt.readU32();
        if (!list.isNull()) {
            for (var j = 0; j < n; j++) {
                var m = list.add(j * Process.pointerSize).readPointer();
                var nm = cstr(sel_getName(method_getName(m)));
                if (nm && METHOD_KW_RE.test(nm)) hitsI.push(nm);
            }
            free(list);
        }
        list = class_copyMethodList(object_getClass(cls), cnt);
        n = cnt.readU32();
        if (!list.isNull()) {
            for (var j = 0; j < n; j++) {
                var m = list.add(j * Process.pointerSize).readPointer();
                var nm = cstr(sel_getName(method_getName(m)));
                if (nm && METHOD_KW_RE.test(nm)) hitsC.push(nm);
            }
            free(list);
        }
        if (hitsI.length || hitsC.length) {
            kwHits++;
            emit({t:'kw', name: cname, inst: hitsI, clsM: hitsC});
        }
    }
    if (i % 5000 === 0) send({t:'prog', i:i, n:count});
}

emit({t:'done', nameMatched:nameMatched, kwHits:kwHits});
out.close();
send({t:'done', nameMatched:nameMatched, kwHits:kwHits});
