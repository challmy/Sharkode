package cn.sharkode.mobile;

/** One preview selection. Elapsed time can enable a retry, never a relay. */
final class DirectAttempts {
    private static final long[] BACKOFF_MS={180,1000,2000,4000,8000,15000};
    private int failures;
    private long retryAt;
    private Boolean restriction;
    boolean reserveLastProbe(boolean pro){
        if(failures!=2||restriction!=null)return false;
        restriction=pro;
        return true;
    }
    boolean lastProbe(){return restriction!=null&&failures==2;}
    Boolean finalDenial(){return failures>2?restriction:null;}

    boolean retry(){return failures>0;}
    boolean due(long now){return now>=retryAt;}
    boolean allowRelay(){return failures>=2;}
    void refreshDiscovery(){
        if(allowRelay()&&finalDenial()==null){failures=2;retryAt=0;}
    }
    void reset(){failures=0;retryAt=0;restriction=null;}
    void failed(long now){
        failures=Math.min(BACKOFF_MS.length,failures+1);
        retryAt=now+BACKOFF_MS[failures-1];
    }
}
