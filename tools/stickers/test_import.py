import gzip, json, unittest, zipfile, io
from import_catalog import lottie, read
class TestInput(unittest.TestCase):
    def test_tgs(self):
        doc={'w':512,'h':512,'ip':0,'op':60,'fr':30,'layers':[]}
        self.assertEqual(lottie(gzip.compress(json.dumps(doc).encode())),doc)
        for override in ({'w':4096},{'op':18000},{'assets':[{'p':'https://example.invalid'}]},
                          {'layers':[{'ty':2}]},{'layers':[{'ty':4,'x':'fetch()'}]}):
            with self.assertRaises(ValueError):lottie(json.dumps(doc|override).encode())
        with self.assertRaises(ValueError):lottie(gzip.compress(b' '*(3*1024**2)))
    def test_limits(self):
        f=io.BytesIO()
        with zipfile.ZipFile(f,'w',zipfile.ZIP_DEFLATED) as z:
            z.writestr('compressed',b'x'*1000000)
            z.writestr('short',b'png')
        with zipfile.ZipFile(f) as z:
            for n in z.namelist():
                with self.assertRaises(ValueError):read(z,n,'wrong')
if __name__=='__main__':unittest.main()
