import assert from 'node:assert/strict';
import {overlayMatrix,pageRect} from '../cps/static/js/pdf-annotations.mjs';
const apply=([a,b,c,d,e,f],[x,y])=>[a*x+c*y+e,b*x+d*y+f];
const inverse=m=>{const [a,b,c,d,e,f]=m,z=a*d-b*c;return [d/z,-b/z,-c/z,a/z,(c*f-d*e)/z,(b*e-a*f)/z];};
const base={width:612,height:792,transform:[1,0,0,-1,-30,832],convertToViewportPoint(x,y){return apply(this.transform,[x,y]);}};
let count=0;
for(const rotation of [0,90,180,270]) for(const scale of [1,1.75,3]) {
 const maps={0:[scale,0,0,scale,0,0],90:[0,scale,-scale,0,792*scale,0],180:[-scale,0,0,-scale,612*scale,792*scale],270:[0,-scale,scale,0,0,612*scale]};
 const matrix=maps[rotation];
 const viewportTransform=(()=>{const [a,b,c,d,e,f]=matrix,[g,h,i,j,k,l]=base.transform;return [a*g+c*h,b*g+d*h,a*i+c*j,b*i+d*j,a*k+c*l+e,b*k+d*l+f];})();
 assert.deepEqual(overlayMatrix(viewportTransform,base.transform),matrix);
 const viewport={transform:viewportTransform,width:(rotation%180?792:612)*scale,height:(rotation%180?612:792)*scale,convertToPdfPoint(x,y){return apply(inverse(this.transform),[x,y]);}};
 const points=[[40,80],[140,80],[40,100],[140,100]].map(p=>apply(matrix,p));
 const xs=points.map(p=>p[0]),ys=points.map(p=>p[1]);
 const bounds={left:20,top:35,width:viewport.width,height:viewport.height};
 const rect={left:Math.min(...xs)+20,right:Math.max(...xs)+20,top:Math.min(...ys)+35,bottom:Math.max(...ys)+35};
 pageRect(rect,bounds,viewport,base).forEach((v,i)=>assert.ok(Math.abs(v-[40,80,100,20][i])<.000001));count++;
}
assert.throws(()=>overlayMatrix([1,0,0,1,0,0],[0,0,0,0,0,0]));
console.log(`${count} rotation/zoom coordinate roundtrips passed`);
