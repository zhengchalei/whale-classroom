import sharp from 'sharp'

// icons.mjs rasterizes the shared navigation mark for the web and Android home screens.
// The HTML document links the Apple touch icon directly, while web Android
// picks the square PNGs listed in the manifest. Flutter uses its own density
// directories so the native launcher can draw the same mark without loading
// the web bundle or requesting an image from a server.

for (const size of [180, 192, 512]) {
  // Reserve one eighth on every edge for rounded icon masks.
  const inset = size / 8 | 0
  const mark = await sharp('public/whale.svg', {density: 600}).resize(size - inset * 2).png().toBuffer()
  await sharp({create:{width:size,height:size,channels:3,background:'#f1f8ff'}})
    .composite([{input:mark, gravity:'center'}]).png().toFile(`public/icon-${size}.png`)
}

// androidIcons maps platform density folders to their expected launcher pixel dimensions.
const androidIcons = new Map([
  ['mdpi',48], ['hdpi',72], ['xhdpi',96], ['xxhdpi',144], ['xxxhdpi',192],
])
for (const [density,size] of androidIcons) {
  // Render the Android launcher mark square so the operating system applies its own icon mask.
  await sharp('public/whale.svg', {density:600})
    .resize(size,size,{fit:'contain',background:'#f1f8ff'})
    .png()
    .toFile(`apps/whale_classroom/android/app/src/main/res/mipmap-${density}/ic_launcher.png`)
}
