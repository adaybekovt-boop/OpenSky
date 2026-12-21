// The build script prepends the app's StickerView and StickerHover declarations.
@MainActor
func save(_ img: CGImage, _ name: String) throws {
    let rep=NSBitmapImageRep(cgImage:img)
    try rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:name+".png"))
}
@MainActor
func icon(_ img:NSImage,_ name:String,_ size:CGFloat=192) throws {
    let orig=img.size
    guard orig.width>0 else {print("missing",name);return}
    let w=Int(size), h=Int(size*orig.height/orig.width)
    let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current=NSGraphicsContext(cgContext:ctx,flipped:false)
    img.draw(in:CGRect(x:0,y:0,width:w,height:h))
    NSGraphicsContext.restoreGraphicsState()
    try save(ctx.makeImage()!,name)
}
@MainActor
func makeAssets() throws {
    _ = NSApplication.shared
    try panels()
    let note = "Главное с WWDC\n\nВ macOS Tahoe можно отправить письмо из Spotlight, а в FaceTime появятся субтитры с переводом."
    for on in [false,true] {
        let hover = StickerHover()
        hover.on=on
        let render=ImageRenderer(content:StickerView(text:note,tilt:-3,hover:hover))
        render.scale=7
        if let img=render.cgImage {try save(img,on ? "hover":"sticker")}
    }
    let cursor=NSCursor.arrow
    print("arrow",cursor.image.size,cursor.hotSpot)
    try icon(cursor.image,"arrow",160)
    let apps=["/System/Library/CoreServices/Finder.app","/System/Cryptexes/App/System/Applications/Safari.app","/System/Applications/Messages.app","/System/Applications/Mail.app","/System/Applications/Maps.app","/System/Applications/Photos.app","/System/Applications/FaceTime.app","/System/Applications/Notes.app","/System/Applications/Music.app","/System/Applications/System Settings.app","/System/Applications/Reminders.app"]
    for (n,url) in apps.enumerated() {try icon(NSWorkspace.shared.icon(forFile:url),"dock\(n)")}
    for sym in ["mic.fill","checkmark","battery.100percent","wifi","magnifyingglass","switch.2","apple.logo","sidebar.left","chevron.left","chevron.right","square.and.arrow.up","plus","square.on.square","arrow.clockwise","trash","lock.fill","xmark","globe","doc.text","sparkle.magnifyingglass","ellipsis","line.3.horizontal","safari","clock","arrow.up.left","chevron.down","macwindow","newspaper"] {
        let render=ImageRenderer(content:Image(systemName:sym).font(.system(size:32,weight:.medium)).foregroundColor(.white).padding(1))
        render.scale=3
        if let img=render.cgImage {try save(img,sym)}
    }
}
try makeAssets()
