import Foundation

/// Bound the container before the OS bitmap decoder is invoked. No animated
/// private PNG, embedded profiles, or unbounded text expansion in manifests.
enum NXStickerStill {
    static func valid(_ bytes: Data, mime: String) -> Bool {
        guard (24...524288).contains(bytes.count) else { return false }
        let b = [UInt8](bytes)
        func u32(_ i:Int) -> Int { (0..<4).reduce(0) { ($0<<8) | Int(b[i+$1]) } }
        if mime == "image/png" {
            guard b.starts(with:[137,80,78,71,13,10,26,10]), (1...512).contains(u32(16)), (1...512).contains(u32(20)) else { return false }
            var p=8, image=false
            while p+12<=b.count {
                let n=u32(p), type=String(decoding:b[p+4..<p+8],as:UTF8.self)
                guard p+12+n<=b.count, !["acTL","fcTL","fdAT","iCCP","iTXt","zTXt"].contains(type) else { return false }
                if p==8 { guard type=="IHDR",n==13 else { return false } }
                else if type=="IHDR" { return false }
                if type=="IDAT" { image=true }
                p+=n+12
                if type=="IEND" { return n==0 && p==b.count && image }
            }
        } else if mime=="image/jpeg", b[0]==255,b[1]==216 {
            var p=2
            while p+9<b.count, b[p]==255 {
                let marker=b[p+1], n=Int(b[p+2])*256+Int(b[p+3])
                guard n>=2,p+n+2<=b.count else { return false }
                if [192,193,194].contains(marker) {
                    return n>=8 && (1...512).contains(Int(b[p+5])*256+Int(b[p+6])) &&
                        (1...512).contains(Int(b[p+7])*256+Int(b[p+8]))
                }
                if marker==218 { return false }
                p+=2+n
            }
        }
        return false
    }

    static func motion(_ bytes:Data,width:Int,height:Int) -> Bool {
        guard (44...524288).contains(bytes.count),(1...512).contains(width),(1...512).contains(height) else { return false }
        let b=[UInt8](bytes)
        func u(_ p:Int,_ n:Int) -> Int { (0..<n).reduce(0) { $0 | (Int(b[p+$1]) << (8*$1)) } }
        func tag(_ p:Int) -> String { String(decoding:b[p..<p+4],as:UTF8.self) }
        guard tag(0)=="RIFF",u(4,4)+8==b.count,tag(8)=="WEBP",tag(12)=="VP8X",
              u(16,4)==10,b[20]&2==2,u(24,3)+1==width,u(27,3)+1==height,
              tag(30)=="ANIM",u(34,4)==6 else { return false }
        var p=44,count=0,time=0
        while p+24<=b.count {
            let n=u(p+4,4), end=p+8+n
            guard tag(p)=="ANMF",n>=29,end<=b.count else { return false }
            let w=u(p+14,3)+1,h=u(p+17,3)+1,ms=u(p+20,3)
            guard 2*u(p+8,3)+w<=width,2*u(p+11,3)+h<=height,ms>=10 else { return false }
            var q=p+24
            if tag(q)=="ALPH" { let length=u(q+4,4); q+=8+length+(length&1) }
            guard q+13<=end else { return false }
            let len=u(q+4,4)
            guard q+8+len+(len&1)==end else { return false }
            if tag(q)=="VP8L" {
                guard b[q+8]==47,1+(u(q+9,4)&16383)==w,1+((u(q+9,4)>>14)&16383)==h else { return false }
            } else {
                guard tag(q)=="VP8 ",len>=10,u(q+11,3)==0x2a019d,(u(q+14,2)&16383)==w,(u(q+16,2)&16383)==h else { return false }
            }
            time+=ms; count+=1
            if time>6000 || count>120 { return false }
            p=end+(n&1)
        }
        return count>=2 && p==b.count
    }
}
