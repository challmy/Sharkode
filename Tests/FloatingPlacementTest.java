package cn.sharkode.mobile;

public final class FloatingPlacementTest {
    public static void main(String[] args){
        for(int w:new int[]{300,500,820}){
            for(int x=0;x<=w-260;x+=5){
                for(int y:new int[]{0,63,64,200}){
                    int q=FloatingPlacement.qualityLeft(w,320,68,44,10,x,y,260);
                    if(w<=320&&q!=-1)throw new AssertionError("portrait");
                    if(w>=500&&q<0)throw new AssertionError("missing");
                    if(q<0)continue;
                    if(q<10||q+68>w-10)throw new AssertionError("insets");
                    if(y<64&&x<q+78&&x+270>q)throw new AssertionError("overlap");
                }
            }
        }
    }
}
