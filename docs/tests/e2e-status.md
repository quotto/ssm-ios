# Maestro E2Eの検証状況

Androidの画面・UI仕様49件からVoiceOver関連の00040、00051、00124、00133を除いた45件に対応するiOSの仕様IDとMaestroフローを用意した。追加の共有メンバー操作を含めて46フローを実行する。`main`向けPull Requestの作成・更新時にXcode CloudのSimulator BuildアクションからMaestroを起動する。失敗はBuildログに警告を記録し、PR品質ゲートは設けない。JUnitとデバッグファイルはローカル実行では`DerivedData/ssm-maestro/`に保存するが、Xcode Cloudのダウンロード成果物には含まれない。

[CI実行 #7](https://github.com/quotto/ssm-ios/actions/runs/43662835058)ではVoiceOver関連を削除する前の49仕様中42件成功、7件失敗した。[CI実行 #8](https://github.com/quotto/ssm-ios/actions/runs/43665579409)と[CI実行 #9](https://github.com/quotto/ssm-ios/actions/runs/43671699707)はGitHub Actionsの支払いまたは利用上限でジョブ開始前に停止し、テスト結果はない。

2026年11月15日の最初のローカル通し実行では、無署名ビルドで46フロー中43件成功、00007、00008、00136の3件が失敗した。Safariの初回案内への対応後、00007と00008は単独成功した。続いて`CODE_SIGNING_ALLOWED=YES`でXcode標準の「Sign to Run Locally」署名を付け、App Store Connect APIキーなしで専用iOS 26.4 Simulatorへインストールした。修正後の通し実行は**46フローすべて成功**し、JUnitでも通常45件と文字サイズ拡大1件の失敗・エラー0件を確認した。

## 未確認・制約

| 仕様ID | 現状 |
| --- | --- |
| 00044, 00067 | Androidの画面再作成に相当するViewの破棄・再生成は回転操作だけでは保証されない。00067の回転後復帰はローカル実行で成功した。 |
| 00048 | 削除処理中の表示と重複操作防止を追加し、実行 #5 で成功した。 |
| 00136 | 完全に無署名のSimulatorアプリではFirebase AuthがKeychainで`-34018`を返した。Xcode標準の「Sign to Run Locally」で署名したビルドでは、APIキーなしで共有作成と全削除がiOS 26.4 Simulatorで単独成功し、その後の通し実行でも成功した。Xcode CloudのPR向け実行では未検証。 |
| 00007、00008 | Safariの初回案内を閉じる手順の追加後、それぞれ単独成功し、修正後の通し実行でも成功した。 |

VoiceOver関連の4仕様とMaestroフローは依頼に従って削除した。これらのアクセシビリティ要件自体は変更していない。

00006はE2E専用の隔離DBと管理ディレクトリについて、実際のバックアップ除外属性と`.log`ファイル数をアプリで計算し、Maestroで結果を確認する。通常利用データのディレクトリは試験で開かない。

最新のローカル通し実行では、Xcode標準のSimulator署名を付けたE2E用ビルドを使用した。署名後のアプリ起動をMaestro実行前に確認し、起動不能なビルドで全フローが失敗し続けることを防ぐ。VoiceOver関連の試験は削除済みであり、共有APIのサーバー側データは直接検査していない。
