// Sons da tela do cliente, sintetizados aqui (sem material de terceiros).
// Uso: node scripts/customer-display/sounds.mjs <pasta de saída>
import fs from 'node:fs';
const R=44100,dir=process.argv[2];
function make(name,dur,notes,peak){const n=Math.round(R*dur),b=new Float64Array(n);
 for(const{t,f,d,g=1,h=[1,.28,.1],a=.004}of notes){const s=Math.round(t*R);for(let i=s;i<n;i++){const x=(i-s)/R;const env=Math.min(1,x/a);let v=0;h.forEach((k,j)=>{v+=k*Math.exp(-x/(d/(1+j*.9)))*Math.sin(2*Math.PI*f*(j+1)*x)});b[i]+=g*env*v}}
 // eco curto e discreto
 if(dur>.3)for(const[dl,k]of[[.061,.16],[.103,.1]]){const q=Math.round(dl*R);for(let i=n-1;i>=q;i--)b[i]+=k*b[i-q]}
 const fade=Math.round(R*Math.min(.12,dur*.35));for(let i=0;i<fade;i++)b[n-1-i]*=i/fade;
 let m=0;for(const v of b)m=Math.max(m,Math.abs(v));const o=Buffer.alloc(44+n*2);o.write('RIFF',0);o.writeUInt32LE(36+n*2,4);o.write('WAVEfmt ',8);o.writeUInt32LE(16,16);o.writeUInt16LE(1,20);o.writeUInt16LE(1,22);o.writeUInt32LE(R,24);o.writeUInt32LE(R*2,28);o.writeUInt16LE(2,32);o.writeUInt16LE(16,34);o.write('data',36);o.writeUInt32LE(n*2,40);
 for(let i=0;i<n;i++)o.writeInt16LE(Math.round(b[i]/m*peak*32767),44+i*2);fs.writeFileSync(dir+'/'+name+'.wav',o);console.log(name,o.length)}
// Toque: gota seca, grave o bastante para não cansar.
make('tap',.05,[{t:0,f:1320,d:.009,h:[1,.2],a:.0008},{t:0,f:660,d:.012,g:.5,h:[1],a:.0008}],.35);
// Venda concluída: dó-mi-sol-dó subindo, de vibrafone.
make('sale_done',.95,[[0,523.25],[.09,659.25],[.18,783.99],[.29,1046.5]].map(([t,f],i)=>({t,f,d:i==3?.3:.18,g:i==3?1:.8})),.6);
// Caixa aberto: duas notas e um acorde claro, como um convite.
make('cashier_open',.9,[{t:0,f:587.33,d:.13,g:.75},{t:.12,f:880,d:.16,g:.85},{t:.25,f:1174.66,d:.26,g:.9},{t:.25,f:739.99,d:.24,g:.5}],.6);
