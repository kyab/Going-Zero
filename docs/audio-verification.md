# 音声入出力の確認手順

## ローカルビルド

macOS 14.4 以降、Xcode、CocoaPods、Essentia の C++ ヘッダーとライブラリ、Eigen、FFTW、TagLib、libyaml、libsamplerate が必要。`/usr/local` に既存の Essentia がある場合はそのまま使える。Apple Silicon の Homebrew 標準パス `/opt/homebrew` も検索する。Essentia がない場合の構成は [CI のビルド手順](../.github/workflows/build.yml) を参照。

```sh
git submodule update --init --recursive
pod install
xcodebuild -workspace 'Going Zero.xcworkspace' -scheme 'Going Zero' \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath ./DerivedData/tap \
  ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
open './DerivedData/tap/Build/Products/Debug/Going Zero.app'
```

仮想ドライバ版は Going Zero Driver をインストールし、Core Audio Tap 版を終了してから起動する。

```sh
xcodebuild -workspace 'Going Zero.xcworkspace' -scheme 'Going Zero' \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath ./DerivedData/virtual-driver \
  GOING_ZERO_AUDIO_DEFINITIONS=GOING_ZERO_USE_VIRTUAL_DRIVER \
  ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
open './DerivedData/virtual-driver/Build/Products/Debug/Going Zero.app'
```

Release を確認するときは `Debug` を `Release` に変える。Xcode で開く場合は `.xcworkspace` を使用。安定した署名で権限の再確認を避けるにはローカルの開発署名を使う。

## 実機での確認

1. 物理出力を選び、Audio MIDI 設定で 48 kHz にする。ブラウザや別のプレーヤーで、左右が異なる音源と一定テンポのクリック音源を再生する。Core Audio Tap 版を起動してシステム音声収録を許可し、既定出力とレートが変更されず、左右の波形・エフェクト・拍表示が反応することを確かめる。音源が止まれば加工音も止まり、自己取り込みが起きないことを確認する。
2. 再生中に出力機器を切り替え、さらに対応機器で 44.1 kHz に変更する。加工と拍表示が再開し、切り替え前のループおよびキューが残ることを確認する。48 kHz と 44.1 kHz の両方で数分再生し、途切れや原音の二重再生がないか聴く。終了後は原音のみになる。
3. システム設定で Going Zero のシステム音声収録を拒否または無効にして再起動する。原音が残り、原因と再試行方法が表示されることを確認する。権限を許可して再試行する。
4. 仮想ドライバ版では、最初に Going Zero Device と物理出力のレートを不一致にして起動する。原音が流れ、既定出力と両レートが変わらず、Audio MIDI 設定の案内が出ることを確認する。手動で 44.1 kHz または 48 kHz にそろえて再試行し、加工と音量同期を確認する。既定出力を変えずに終了すると元の出力へ戻ること、実行中に別の物理出力を選ぶと通知や自動追従はなく、終了してもその選択は上書きされないことを確認する。

仮想出力だけの環境でビルドや合成信号のテストが通っても、物理出力での再生、権限、機器切り替えやクロックずれの確認にはならない。
