import SwiftUI

/// One self-contained page. It opens in any browser, without a connection.
enum WebReport {
    private struct Line: Encodable {
        let name: String, color: String, unit: String
        let places: Int
        let low: Double, high: Double
        let marks: [[Double?]]
    }
    private struct Graph: Encodable {
        let title: String
        let span: Double, low: Double, high: Double
        let right: [Double]?
        let mean: Double?
        let frames: Bool
        let lines: [Line]
    }
    private struct Card: Encodable { let name: String, value: String, color: String }
    private struct Group: Encodable { let title: String, color: String, heads: [String], rows: [[String]] }
    private struct Page: Encodable {
        let name: String, about: String, note: String, notes: String, slow: String
        let bands: [Card]
        let shares: [Double]
        let figures: [Card]
        let charts: [Graph]
        let groups: [Group]
    }

    @MainActor
    static func page(_ session: Session, _ report: Report, _ charts: [Chart]) throws -> Data {
        let graphs = charts.map { chart in
            Graph(title: chart.title, span: max(0.001, chart.span), low: chart.range.lowerBound, high: chart.range.upperBound,
                  right: chart.lines.contains(where: \.right) ? [chart.rightRange.lowerBound, chart.rightRange.upperBound] : nil,
                  mean: chart.mean, frames: chart.singleFrames,
                  lines: chart.lines.map { line in
                      let scale = line.scale ?? (line.right ? chart.rightRange : chart.range)
                      return Line(name: line.name, color: css(line.color), unit: line.unit, places: line.places,
                                  low: scale.lowerBound, high: scale.upperBound,
                                  marks: line.marks.map { [round3($0.t), $0.v.flatMap { $0.isFinite ? round3($0) : nil }] })
                  })
        }
        let page = Page(name: session.name,
            about: (session.reportDevice ?? "iPhone") + " · " + date(session) + " · " + clock(report.from) + " – " + clock(report.to),
            note: session.note ?? "", notes: report.notes, slow: report.slowFrames,
            bands: report.stability.enumerated().map { Card(name: $1.0, value: $1.1, color: css(Tone.bands[$0])) },
            shares: report.bins.map { $0 ?? 0 },
            figures: report.figures.map { Card(name: $0.0, value: $0.1, color: css($0.2)) }, charts: graphs,
            groups: report.sections.map { Group(title: $0.title, color: css($0.color), heads: $0.heads, rows: $0.rows) })
        // JSONEncoder writes "/" as "\/", so the data can never close the script element.
        let json = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        return Data((head + json + tail).utf8)
    }

    private static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    private static func css(_ color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255))
    }

    private static let head = #"""
<!doctype html><html lang="tr"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Pulse · Seans raporu</title><style>
body{margin:0;background:#090c11;color:#f2f6fb;font:15px system-ui,sans-serif;font-variant-numeric:tabular-nums}
main{max-width:960px;margin:auto;padding:18px}h1{margin:4px 0}small,.dim{color:#98a4b5}
.card{background:#151a23;border-radius:16px;padding:14px;margin:12px 0}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px}.grid .card{margin:0}
.grid b{display:block;font-size:20px;margin-top:4px}.plot{position:relative;touch-action:pan-y;cursor:crosshair}
canvas{width:100%;height:200px;display:block}.bar{position:absolute;top:8px;bottom:22px;width:1px;background:#fffb}
.tip{position:absolute;top:10px;background:#000c;border-radius:8px;padding:7px;font-size:12px;font-weight:700;pointer-events:none}
.key span{margin-right:12px;font-size:12px;font-weight:700}table{width:100%;border-collapse:collapse}
td,th{padding:5px 0;text-align:right}td:first-child,th:first-child{text-align:left}td:first-child{color:#98a4b5}
.strip{display:flex;height:9px;margin:10px 0}[hidden]{display:none}
</style><main></main><script>const D=
"""#

    private static let tail = #"""
;
const root=document.querySelector('main'),plots=[],pad=38
const make=(tag,parent,text,cls)=>{const e=document.createElement(tag);if(text!=null)e.textContent=text;if(cls)e.className=cls;parent.append(e);return e}
const clock=t=>[Math.floor(t/60),Math.floor(t%60)].map(n=>String(n).padStart(2,'0')).join(':')
make('small',root,'PULSE / SEANS RAPORU');make('h1',root,D.name);make('div',root,D.about,'dim')
if(D.note)make('p',root,D.note)
const grid=make('div',root,null,'grid');grid.style.marginTop='14px'
for(const f of D.figures){const c=make('div',grid,null,'card');make('small',c,f.name);make('b',c,f.value).style.color=f.color}
function at(m,t){let a=0,b=m.length;while(a<b){const c=(a+b)>>1;if(m[c][0]<t)a=c+1;else b=c}return a}
function near(m,t){const i=at(m,t);const p=[m[i-1],m[i]].filter(Boolean).sort((x,y)=>Math.abs(x[0]-t)-Math.abs(y[0]-t))[0];return p&&Math.abs(p[0]-t)<=1.5?p[1]:null}
function draw(p){
 const {c,g}=p,W=c.clientWidth,H=c.clientHeight,k=Math.min(2,devicePixelRatio||1);if(!W)return
 c.width=W*k;c.height=H*k;const x=c.getContext('2d');x.scale(k,k);x.font='11px system-ui'
 const w=W-2*pad,top=8,low=H-22,X=t=>pad+w*t/g.span,Y=(v,a,b)=>low-(v-a)/(b-a)*(low-top)
 const rule=(a,b,c1,d,color,dash=[])=>{x.beginPath();x.moveTo(a,b);x.lineTo(c1,d);x.strokeStyle=color;x.setLineDash(dash);x.lineWidth=1;x.stroke();x.setLineDash([])}
 const label=(a,b)=>n=>(a+(b-a)*n/4).toFixed(b-a<20?1:0)
 for(let n=0;n<=4;n++){const y=low-(low-top)*n/4;rule(pad,y,W-pad,y,'#232a35');x.fillStyle='#98a4b5';x.textAlign='right';x.fillText(label(g.low,g.high)(n),pad-5,y+4)
  if(g.right){x.fillStyle='#ff946e';x.textAlign='left';x.fillText(label(...g.right)(n),W-pad+5,y+4)}
  const t=g.span*n/4;rule(X(t),top,X(t),low,'#232a35');x.fillStyle='#98a4b5';x.textAlign='center';x.fillText(clock(t),X(t),H-5)}
 x.save();x.beginPath();x.rect(pad-1,top-2,w+2,low-top+4);x.clip()
 for(const l of [...g.lines].reverse()){x.beginPath();let last=null
  for(const [t,v] of l.marks){if(v==null){last=null;continue}
   if(last==null||t-last>2.5)x.moveTo(X(t),Y(v,l.low,l.high));else x.lineTo(X(t),Y(v,l.low,l.high));last=t}
  x.strokeStyle=l.color;x.lineWidth=g.frames?1.1:1.6;x.lineJoin='round';x.stroke()}
 x.restore();if(g.mean!=null)rule(pad,Y(g.mean,g.low,g.high),W-pad,Y(g.mean,g.low,g.high),'#ffd166',[6,4])}
function show(e){const r=e.currentTarget.getBoundingClientRect(),w=r.width-2*pad,s=Math.min(1,Math.max(0,(e.clientX-r.left-pad)/w))
 for(const p of plots){const t=s*p.g.span,px=pad+w*s;p.bar.hidden=p.tip.hidden=false;p.bar.style.left=px+'px'
  p.tip.style.left=s<.5?px+8+'px':'auto';p.tip.style.right=s<.5?'auto':r.width-px+8+'px';p.tip.replaceChildren();make('div',p.tip,clock(t))
  for(const l of p.g.lines){const v=near(l.marks,t);make('div',p.tip,l.name+'  '+(v==null?'—':v.toFixed(l.places)+l.unit)).style.color=l.color
   if(p.g.frames){const m=l.marks.slice(at(l.marks,t-.5),at(l.marks,t+.5)).reduce((a,b)=>Math.max(a,b[1]??0),0);if(m)make('div',p.tip,'O saniyede en uzun  '+m.toFixed(1)+' ms').style.color='#ffa040'}}}}
for(const g of D.charts){const c=make('div',root,null,'card');make('b',c,g.title);const key=make('div',c,null,'key')
 for(const l of g.lines)make('span',key,'● '+l.name).style.color=l.color
 const box=make('div',c,null,'plot'),p={g,c:make('canvas',box),bar:make('i',box,null,'bar'),tip:make('div',box,null,'tip')}
 p.bar.hidden=p.tip.hidden=true;box.onpointermove=box.onpointerdown=show;plots.push(p)
 if(g.title.startsWith('Kare süresi')){make('small',c,'FPS stabilitesi   ·   '+D.slow);const s=make('div',c,null,'strip')
  D.shares.forEach((n,i)=>{const b=make('i',s);b.style.width=n+'%';b.style.background=D.bands[i].color})
  const k=make('div',c,null,'key');for(const b of D.bands)make('span',k,b.name+' FPS '+b.value).style.color=b.color}}
for(const g of D.groups){const t=make('table',make('div',root,null,'card')),h=make('tr',t);make('th',h,g.title).style.color=g.color
 const wide=g.rows.some(r=>r.length===3);if(wide)for(const n of g.heads)make('th',h,n,'dim')
 for(const r of g.rows){const e=make('tr',t);r.forEach((v,i)=>{const d=make('td',e,v);if(wide&&r.length===2&&i)d.colSpan=2})}}
make('p',root,D.notes,'dim');const all=()=>plots.forEach(draw);addEventListener('resize',all);all()
</script></html>
"""#
}
