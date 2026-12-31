"""Check Web controls in the reduced viewport supplied by CanvasDialog."""
from pathlib import Path
import subprocess,tempfile,sys,zipfile,base64,shutil
root=Path(__file__).resolve().parents[1]
host=(root/'Android/src/cn/sharkode/mobile/CanvasDialog.java').read_text()
assert 'safeArea.addView(web' in host and 'safeArea.setOnApplyWindowInsetsListener' in host
assert 'setContentView(safeArea)' in host and 'WindowInsets.Type.displayCutout()' in host
chrome=shutil.which('chromium') or '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
with zipfile.ZipFile(sys.argv[1]) as apk:
    html=apk.read('assets/canvas.html').decode().replace('__MARK__',base64.b64encode(apk.read('assets/wordmark.png')).decode())
mock="""<script>
window.Shark={target:()=>'',watched:()=>'[]',vibrate(){},rpc(){}};
</script>"""
with tempfile.TemporaryDirectory() as tmp:
    path=Path(tmp)/'safe.html'
    path.write_text(mock+html+"""<script>
let passed=true;
function check(){
 let h=head.getBoundingClientRect(),d=dock.getBoundingClientRect();
 passed=passed&&h.top>=10&&h.bottom<d.top&&d.bottom<=innerHeight&&h.left>=0&&h.right<=innerWidth
}
check();
let word=Math.min(106,Math.max(65,innerWidth-247));
Shark.brandBounds=()=>JSON.stringify([20,7.5,29,29,55,9.5,word,25]);
alignBrand();
for(let direction of [true,false]){
 welcome(direction);
 const mark=el('welcome').querySelector('.lockup'),anim=mark.getAnimations()[0];
 anim.pause();
 for(let t of [0,560,1119.99]){
  anim.currentTime=t;
  let r=mark.getBoundingClientRect();
  passed=passed&&(t===560?r.top>innerHeight*.35&&r.width>word+35:Math.abs(r.left-20)<1&&Math.abs(r.width-word-35)<1&&Math.abs(r.top-7.5)<=1);
 }
 anim.cancel();el('welcome').remove();el('brand').firstChild.style.visibility=''
}
enter({id:'test',title:'长标题'.repeat(20),key:'test',provider:'Codex'});compose(true);check();
canvasBottom(28);passed=passed&&dock.getBoundingClientRect().bottom<=innerHeight-44;
canvasBottom(0);passed=passed&&dock.getBoundingClientRect().bottom===innerHeight-16;
el('entry').focus();
Object.defineProperty(window,'visualViewport',{configurable:true,value:{height:innerHeight-160,offsetTop:0}});
canvasBottom();passed=passed&&dock.getBoundingClientRect().bottom===innerHeight-176;
document.title=passed?'PASS':'FAIL'
</script>""")
    for w,h,left,top,right,bottom in [(360,800,0,48,0,24),(393,852,0,60,0,340),(852,393,54,26,16,20),(320,660,0,32,0,266)]:
        frame=Path(tmp)/'host.html'
        frame.write_text(f'<iframe style="border:0;position:absolute;left:{left}px;top:{top}px" width="{w-left-right}" height="{h-top-bottom}" src="safe.html" onload="document.title=this.contentDocument.title"></iframe>')
        out=subprocess.check_output([chrome,'--headless','--no-first-run','--allow-file-access-from-files','--disable-background-networking','--user-data-dir='+tmp+'/profile','--virtual-time-budget=400','--dump-dom',frame.as_uri()],stderr=subprocess.DEVNULL,timeout=25).decode()
        assert '<title>PASS</title>' in out,out[:500]
        print('PASS',w,h,left,top,right,bottom)
